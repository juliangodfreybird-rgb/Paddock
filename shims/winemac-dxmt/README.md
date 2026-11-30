# Paddock winemac.so for DXMT

DXMT v0.80 cannot attach D3D11 swapchains to windows with upstream/Gcenx Wine 11.x:

1. Gcenx builds hide winemac.so's internal symbols, so DXMT's dlsym lookups fail.
2. DXMT's private copy of `struct macdrv_win_data` predates Wine 11's layout
   (`client_view` moved from slot 4 to slot 3).
3. Wine 11 only creates a window's client view for OpenGL/Vulkan "client surfaces";
   DXMT never requests one, so the view is NULL.
4. window_surface flushes hide the client view; DXMT never re-shows it (it presents
   straight to Metal), so the game renders behind a black window.

Fix: build Wine's winemac.so ourselves (same version + Staging patches as the engine),
append `dxmt_compat.c` to `dlls/winemac.drv/window.c` (exports a CrossOver-style
`macdrv_functions` table with an old-layout `get_win_data` that creates the client
surface on demand), and add a `dxmt_client_view` bit to `struct macdrv_win_data`
(macdrv.h) that `surface.c`'s flush checks before hiding the view.

Verified 2026-11-27: a D3D11 Steam game renders through DXMT on an
M5 / macOS 26.6 / wine-staging 11.21 / DXMT v0.80.
Window resize tracking (paddock_dxmt_sync_view_frame, hooked at the end of macdrv_WindowPosChanged) fixed picture size and mouse hit-testing.

## Build (x86_64 under Rosetta, Command Line Tools only)
    brew install bison mingw-w64
    curl -LO https://dl.winehq.org/wine/source/11.x/wine-11.21.tar.xz
    curl -L -o staging.tar.gz https://github.com/wine-staging/wine-staging/archive/refs/tags/v11.21.tar.gz
    tar xf wine-11.21.tar.xz && tar xzf staging.tar.gz
    python3 -I wine-staging-11.21/staging/patchinstall.py --all --backend=patch --no-autoconf -d wine-11.21
    cd wine-11.21 && perl tools/make_requests
    # apply macdrv.h + surface.c dxmt_client_view change; append dxmt_compat.c to window.c
    CLT=/Library/Developer/CommandLineTools/usr/bin SDK=$CLT/../../SDKs/MacOSX.sdk
    arch -x86_64 /bin/zsh -c "PATH=/opt/homebrew/opt/bison/bin:$CLT:/usr/bin:/bin ./configure \
      --enable-win64 --enable-archs=x86_64 --disable-tests --without-x --without-freetype ... \
      CC='$CLT/clang -arch x86_64 -isysroot $SDK' CFLAGS='-O2 -fvisibility=default'"
    arch -x86_64 make -j10 dlls/winemac.drv/winemac.so
Install into the DXMT-derived engine's lib/wine/x86_64-unix/ (keep winemac.so.orig).

## Additional source changes (review fixes, 2026-11-27)
- macdrv.h: add `struct client_surface *dxmt_surface;` after the `dxmt_client_view` bit.
- window.c `macdrv_DestroyWindow`: take `data->dxmt_surface` (set it NULL) before
  `destroy_cocoa_window`, and call `client_surface_release()` on it after `free(data)`.
- dxmt_compat.c never returns NULL to DXMT (static empty record), releases the window
  lock before DXMT's Cocoa calls, and creates at most one client surface per window.
