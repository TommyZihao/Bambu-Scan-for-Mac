#!/bin/bash
# Offline source-level regression. No timing, Wine, live IPC, scanner or installed app.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p ../build
work="$(mktemp -d ../build/test-2d.XXXXXXXX)"
cleanup() {
    for path in "$work"/*; do
        if [[ -f "$path" ]]; then /bin/unlink "$path"; fi
    done
    rmdir "$work"
}
trap cleanup EXIT
sdk="$(xcrun --sdk macosx --show-sdk-path)"
if [[ -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk ]]; then
    sdk=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
fi

base=source/cudart64_12_unix.c
patch -s -F 0 -p1 -o "$work/flat.c" "$base" < contiguous.patch
patch -s -F 0 -p1 -o "$work/fair.c" "$base" < fairshare.patch
patch -s -F 0 -p1 -o "$work/both.c" "$work/fair.c" < contiguous.patch
patch -s -F 0 -p1 -o "$work/reverse.c" "$work/flat.c" < fairshare.patch
cmp "$work/both.c" "$work/reverse.c"
patch -s -F 0 -p1 -o "$work/narrow.c" "$work/flat.c" < narrow.patch
patch -s -F 0 -p1 -o "$work/narrow-fair.c" "$work/both.c" < narrow.patch
patch -s -F 0 -p1 -o "$work/fair-last.c" "$work/narrow.c" < fairshare.patch
cmp "$work/narrow-fair.c" "$work/fair-last.c"
run() {
    local src="$1"
    shift
    cp "$src" "$work/tested-bridge.c"
    printf 'Testing %s %s\n' "${src##*/}" "$*"
    clang -O2 -Wall -Wextra -Werror -isysroot "$sdk" -mmacosx-version-min=26.0 \
        -I"$work" -Isource "$@" contiguous-test.c -lpthread -o "$work/check"
    "$work/check"
}
run "$base" -arch x86_64 -DORIGINAL
run "$work/flat.c" -arch x86_64
run "$work/both.c" -arch x86_64
run "$work/both.c" -arch arm64 -fsanitize=address,undefined -fno-sanitize-recover=all
run "$work/narrow.c" -arch x86_64 -DNARROW
run "$work/narrow-fair.c" -arch x86_64 -DNARROW
run "$work/narrow-fair.c" -arch arm64 -DNARROW -fsanitize=address,undefined -fno-sanitize-recover=all
