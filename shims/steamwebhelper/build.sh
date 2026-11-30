#!/usr/bin/env bash
# Builds the steamwebhelper shim (a tiny Windows x86_64 program) and copies it
# into BottleKit's bundled resources. Requires: brew install mingw-w64
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
out="$here/../../Sources/BottleKit/Resources"
mkdir -p "$out"
x86_64-w64-mingw32-gcc -O2 -Wall -Wextra -municode -mwindows -static \
    -o "$out/paddock-steamwebhelper-shim.exe" "$here/shim.c"
echo "Built $out/paddock-steamwebhelper-shim.exe ($(stat -f %z "$out/paddock-steamwebhelper-shim.exe") bytes)"
