#!/bin/bash
# macport 0.1.2 / x86_64 Wine Unix backend. No prefix or Wine headers required.
set -euo pipefail
cd "$(dirname "$0")"
if [[ $# != 0 && ( $# != 1 || "$1" != --test ) ]]; then
    echo 'Usage: ./build.sh [--test]' >&2
    exit 2
fi
OUT=../../build/usb-dev
mkdir -p "$OUT"
WORK=$(mktemp -d "$OUT/work.XXXXXXXX")
export TMPDIR="$(cd "$WORK" && pwd -P)"
cleanup() {
    python3 - "$WORK" <<'PY'
from pathlib import Path
import shutil, sys
d = Path(sys.argv[1])
if d.parent.name == "usb-dev" and d.name.startswith("work."):
    shutil.rmtree(d)
PY
}
trap cleanup EXIT
check_source() {
    [[ "$(shasum -a 256 "$1" | cut -d' ' -f1)" == "$2" ]] ||
        { echo "Unexpected source: $1" >&2; exit 1; }
}
check_source source/unixlib.h 2fc22702074a5e4bf7ae959d69507651a66dbe0d1fc8f0a4ecda8a0b673f864e
check_source source/unixlib.c b9047a94644e77f54e079c15e775b38f7287d0dd9a176451d2648fb51cc208a4
patch -s -p1 -o "$WORK/hotplug.c" source/unixlib.c <hotplug.patch
check_source "$WORK/hotplug.c" dc3a21424030226829284aedcf07326e17d7457560da02c98b4378a7acc897b6
patch -s -p1 -o "$WORK/unixlib.c" "$WORK/hotplug.c" <stable-device.patch
check_source "$WORK/unixlib.c" 9cbad958a549e1ae24f8a079dd53f668ec5e4e38e1d864a96e3b8c2cd106eb31
SDK=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
[[ -d "$SDK" ]] || SDK="$(xcrun --sdk macosx --show-sdk-path)"
compile() {
    clang -arch x86_64 -O2 -Wall -Wextra -Werror -std=gnu11 -fvisibility=hidden \
        -mmacosx-version-min=26.0 -isysroot "$SDK" -I"$WORK" -Isource \
        -framework CoreFoundation "$@"
}
if [[ $# == 1 ]]; then
    compile -DORIGINAL hotplug_test.c -o "$WORK/original_test"
    compile hotplug_test.c -o "$WORK/hotplug_test"
    # Neither test links IOKit. All USB and registry calls go to fakes.
    nm -u "$WORK/original_test" "$WORK/hotplug_test" >"$WORK/imports"
    if grep -E '(^|[[:space:]])_IO(Service|Registry|Object|Create|Destroy|Iterator)' "$WORK/imports"; then
        echo 'Unexpected IOKit entry point' >&2
        exit 1
    fi
    "$WORK/original_test"
    "$WORK/hotplug_test"
    exit
fi
SO="$WORK/wineusb.so"
compile -dynamiclib "$WORK/unixlib.c" -framework IOKit -Wl,-install_name,wineusb.so -o "$SO"
codesign --force --sign - --options runtime "$SO"
codesign --verify --strict "$SO"
[[ "$(lipo -archs "$SO")" == x86_64 ]]
[[ "$(nm -gjU "$SO")" == ___wine_unix_call_funcs ]]
[[ "$(otool -D "$SO" | tail -1)" == wineusb.so ]]
mv -f "$SO" "$OUT/wineusb.so"
shasum -a 256 "$OUT/wineusb.so"
