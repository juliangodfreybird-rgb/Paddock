#!/bin/bash
set -euo pipefail

version=11.21
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
shim="$repo_root/shims/winemac-dxmt/dxmt_compat.c"
resource="$repo_root/Sources/BottleKit/Resources/winemac-dxmt-wine-staging-$version.so"
mmdevapi_resource="$repo_root/Sources/BottleKit/Resources/mmdevapi-wine-staging-$version.dll"
work_dir="${1:-$HOME/Library/Caches/Paddock/wine-build-script}"
clt=/Library/Developer/CommandLineTools/usr/bin
sdk=/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk
export PATH="/opt/homebrew/opt/bison/bin:$clt:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"

mkdir -p "$work_dir"
cd "$work_dir"
work_dir="$PWD"
lock_dir="$work_dir/.build.lock"
if ! mkdir "$lock_dir"; then
    printf 'Cannot acquire the Wine build lock at %s.\n' "$lock_dir" >&2
    exit 1
fi
download_tmp=
source_tmp=
window_tmp=
resource_tmp=
cleanup() {
    set +e
    if [[ -n "$download_tmp" ]]; then rm -f "$download_tmp"; fi
    if [[ -n "$source_tmp" ]]; then rm -rf "$source_tmp"; fi
    if [[ -n "$window_tmp" ]]; then rm -f "$window_tmp"; fi
    if [[ -n "$resource_tmp" ]]; then rm -f "$resource_tmp"; fi
    rmdir "$lock_dir"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

wine_src="$work_dir/wine-$version"
wine_archive="$work_dir/wine-$version.tar.xz"
staging_archive="$work_dir/wine-staging-$version.tar.gz"

download() {
    local url="$1" archive="$2"
    if [[ ! -f "$archive" ]]; then
        download_tmp="$(mktemp "$archive.part.XXXXXX")"
        curl --fail --location --retry 3 --output "$download_tmp" "$url"
        mv "$download_tmp" "$archive"
        download_tmp=
    fi
}

# Publish the source tree only after staging succeeds, so a retry starts from clean sources.
if [[ ! -d "$wine_src" ]]; then
    download "https://dl.winehq.org/wine/source/11.x/wine-$version.tar.xz" "$wine_archive"
    download "https://github.com/wine-staging/wine-staging/archive/refs/tags/v$version.tar.gz" "$staging_archive"
    source_tmp="$(mktemp -d "$work_dir/.sources.XXXXXX")"
    tar -xf "$wine_archive" -C "$source_tmp"
    tar -xzf "$staging_archive" -C "$source_tmp"
    python3 -I "$source_tmp/wine-staging-$version/staging/patchinstall.py" \
        --all --backend=patch --no-autoconf -d "$source_tmp/wine-$version"
    (cd "$source_tmp/wine-$version" && perl tools/make_requests)
    mv "$source_tmp/wine-$version" "$wine_src"
    rm -rf "$source_tmp"
    source_tmp=
fi

cd "$wine_src"
macdrv=dlls/winemac.drv
if ! grep -Eq 'unsigned int +dxmt_client_view : 1;' "$macdrv/macdrv.h"; then
    perl -0pi -e 's/(^    unsigned int +fullscreen : 1;[^\n]*\n)/$1    unsigned int dxmt_client_view : 1;\n/m
        or die "Missing macdrv_win_data fullscreen bitfield\n"' "$macdrv/macdrv.h"
fi
if ! grep -q '^extern void paddock_dxmt_sync_view_frame' "$macdrv/macdrv.h"; then
    perl -0pi -e 's/(^extern struct macdrv_win_data \*get_win_data\(HWND hwnd\);\n)/$1extern void paddock_dxmt_sync_view_frame(struct macdrv_win_data *data);\n/m
        or die "Missing get_win_data declaration\n"' "$macdrv/macdrv.h"
fi
if ! grep -Fq 'if (data->client_view && !data->dxmt_client_view)' "$macdrv/surface.c"; then
    perl -0pi -e 's/(^        if \()data->client_view(\)\n        \{\n            macdrv_set_view_hidden\(data->client_view, TRUE\);)/$1data->client_view && !data->dxmt_client_view$2/m
        or die "Missing client_view hide in window_surface flush\n"' "$macdrv/surface.c"
fi
if ! grep -q '^    paddock_dxmt_sync_view_frame(data);$' "$macdrv/window.c"; then
    perl -0pi -e 's/(^void macdrv_WindowPosChanged\b.*?^done:\n)(    release_win_data\(data\);)/$1    paddock_dxmt_sync_view_frame(data);\n$2/ms
        or die "Missing macdrv_WindowPosChanged done label\n"' "$macdrv/window.c"
fi
# The window record owns the client surface created for DXMT (one per window).
if ! grep -q 'struct client_surface \*dxmt_surface;' "$macdrv/macdrv.h"; then
    perl -0pi -e 's/(^    unsigned int +dxmt_client_view : 1;[^\n]*\n)/$1    struct client_surface *dxmt_surface;\n/m
        or die "Missing dxmt_client_view bitfield\n"' "$macdrv/macdrv.h"
fi
# ...and macdrv_DestroyWindow releases it once the window record is gone.
if ! grep -q 'Paddock: DXMT client surface owned by the window' "$macdrv/window.c"; then
    perl -0pi -e 's/(^void macdrv_DestroyWindow\(HWND hwnd\)\n\{\n    struct macdrv_win_data \*data;\n)/$1    struct client_surface *dxmt_surface;\n/m
        or die "Missing macdrv_DestroyWindow declarations\n"' "$macdrv/window.c"
    perl -0pi -e 's/(^void macdrv_DestroyWindow\b.*?NtSetEvent\(data->drag_event, NULL\);\n)/$1\n    dxmt_surface = data->dxmt_surface;   \/* Paddock: DXMT client surface owned by the window *\/\n    data->dxmt_surface = NULL;\n/ms
        or die "Missing macdrv_DestroyWindow drag_event\n"' "$macdrv/window.c"
    perl -0pi -e 's/(^void macdrv_DestroyWindow\b.*?    free\(data\);\n)(\})/$1    if (dxmt_surface) client_surface_release(dxmt_surface);\n$2/ms
        or die "Missing macdrv_DestroyWindow free\n"' "$macdrv/window.c"
fi

# mmdevapi reloads unplugged endpoints from their saved FriendlyName ("Speakers (X)") and then wraps it
# again, so each launch with e.g. AirPods disconnected adds another "Speakers (" layer. Unwrap before reuse.
devenum=dlls/mmdevapi/devenum.c
if ! grep -q 'Paddock: unwrap saved FriendlyName' "$devenum"; then
    perl -0pi -e 's/(            && pv\.vt == VT_LPWSTR\)\n        \{\n)(            MMDevice_Create\()pv\.pwszVal(, &guid, curflow,)/$1            \/* Paddock: unwrap saved FriendlyName *\/\n            const WCHAR *prefix = curflow == eCapture ? L"Microphone (" : L"Speakers (";\n            size_t prefix_len = wcslen(prefix), name_len = wcslen(pv.pwszVal);\n            WCHAR *name = pv.pwszVal;\n\n            while (name_len > prefix_len + 1 && !wcsncmp(name, prefix, prefix_len) && name[name_len - 1] == \x27)\x27)\n            {\n                name += prefix_len;\n                name_len -= prefix_len + 1;\n                name[name_len] = 0;\n            }\n$2name$3/
        or die "Missing load_devices_from_reg MMDevice_Create\n"' "$devenum"
fi

shim_marker='/* Paddock DXMT shim follows */'
window="$macdrv/window.c"
if ! grep -Fxq "$shim_marker" "$window" && grep -q 'Paddock: DXMT compatibility table' "$window"; then
    printf '%s already contains an unmarked DXMT shim; remove it or reset the source tree.\n' "$window" >&2
    exit 1
fi
window_tmp="$(mktemp "$PWD/$window.paddock.XXXXXX")"
cp -p "$window" "$window_tmp"
{
    if grep -Fxq "$shim_marker" "$window"; then
        sed '/^\/\* Paddock DXMT shim follows \*\/$/,$d' "$window"
    else
        cat "$window"
        printf '\n'
    fi
    printf '%s\n' "$shim_marker"
    cat "$shim"
} > "$window_tmp"
if cmp -s "$window_tmp" "$window"; then
    rm "$window_tmp"
else
    mv "$window_tmp" "$window"
fi
window_tmp=

# Use the CLT toolchain directly because xcrun cannot run under Rosetta.
arch -x86_64 /bin/bash ./configure \
    --enable-win64 --enable-archs=x86_64 --disable-tests \
    --without-x --without-alsa --without-capi --without-cups --without-dbus \
    --without-ffmpeg --without-fontconfig --without-freetype --without-gettext \
    --without-gphoto --without-gnutls --without-gssapi --without-gstreamer \
    --without-krb5 --without-netapi --without-opencl --without-oss --without-pcap \
    --without-pcsclite --without-pulse --without-sane --without-sdl --without-udev \
    --without-usb --without-v4l2 --without-va --without-wayland \
    CC="$clt/clang -arch x86_64 -isysroot $sdk" \
    CXX="$clt/clang++ -arch x86_64 -isysroot $sdk" \
    CFLAGS='-O2 -fvisibility=default'

perl -0pi -e 'for my $name (qw(SONAME_LIBMOLTENVK SONAME_LIBVULKAN)) {
    my $definition = qq(#define $name "libMoltenVK.dylib");
    s/^(?:#define|\/\* #undef) \Q$name\E\b[^\n]*/$definition/m or $_ .= "\n$definition\n";
}' include/config.h

# make only drives the build (every compiler above is pinned to x86_64), and the CLT make is arm64-only.
make -j10 dlls/winemac.drv/winemac.so
"$clt/nm" -arch x86_64 -gU "$macdrv/winemac.so" | grep -E '[[:space:]]_macdrv_functions$'
resource_tmp="$(mktemp "$resource.XXXXXX")"
cp -p "$macdrv/winemac.so" "$resource_tmp"
mv -f "$resource_tmp" "$resource"
resource_tmp=
printf 'Updated %s\n' "$resource"

make -j10 dlls/mmdevapi/x86_64-windows/mmdevapi.dll
resource_tmp="$(mktemp "$mmdevapi_resource.XXXXXX")"
cp -p dlls/mmdevapi/x86_64-windows/mmdevapi.dll "$resource_tmp"
x86_64-w64-mingw32-strip --strip-debug "$resource_tmp"
mv -f "$resource_tmp" "$mmdevapi_resource"
resource_tmp=
printf 'Updated %s\n' "$mmdevapi_resource"
