#!/bin/bash
# No Wine, GPU SDK downloads, Mac application or scanner are required.
set -euo pipefail
cd "$(dirname "$0")"
if [[ $# != 0 && ( $# != 2 || "$1" != --pair || ! -d "$2" ) ]]; then
    echo "Usage: ./build.sh [--pair existing-scratch-directory]" >&2
    exit 2
fi
WORK=$(mktemp -d ./build.XXXXXXXX)
cleanup() {
    python3 - "$WORK" <<'PYEND'
from pathlib import Path
import sys
work = Path(sys.argv[1])
for filename in ['cudart64_12.so', 'cudart64_12_unix.c', 'hint.c', 'indexed.c']:
    for suffix in ("", ".rej", ".orig"):
        (work / (filename + suffix)).unlink(missing_ok=True)
work.rmdir()
PYEND
}
trap cleanup EXIT
SDK="$(xcrun --sdk macosx --show-sdk-path)"
if [[ -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk ]]; then
    SDK=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
fi
patch -s -p1 -o "$WORK/cudart64_12_unix.c" source/cudart64_12_unix.c <fairshare.patch
[[ "$(git hash-object "$WORK/cudart64_12_unix.c")" == 'ca0fa9691a6328a7f3315a37fddd6d4e1556bf28' ]] || { echo "Unexpected macport fairshare source" >&2; exit 1; }

build_library() {
    clang -arch x86_64 -O2 -Wall -Wextra -dynamiclib -Isource -isysroot "$SDK" -mmacosx-version-min=26.0 \
        "$1" -o "$WORK/cudart64_12.so" -lpthread -Wl,-install_name,@rpath/cudart64_12.so
    codesign --force --sign - --options runtime "$WORK/cudart64_12.so"
    codesign --verify --strict "$WORK/cudart64_12.so"
    mv "$WORK/cudart64_12.so" "$2"
    shasum -a 256 "$2"
}
if [[ $# == 0 ]]; then
    patch -s -F 0 -p1 -o "$WORK/hint.c" "$WORK/cudart64_12_unix.c" <kernel-hint.patch
    patch -s -F 0 -p1 -o "$WORK/indexed.c" "$WORK/hint.c" <ptx-index.patch
    [[ "$(git hash-object "$WORK/indexed.c")" == '755bd010bce3ecc832e047ea9c94f96d3a7c8807' ]] || { echo "Unexpected indexed source" >&2; exit 1; }
    build_library "$WORK/indexed.c" ./cudart64_12.so
else
    build_library source/cudart64_12_unix.c "$2/original.so"
    build_library "$WORK/cudart64_12_unix.c" "$2/fair.so"
fi
