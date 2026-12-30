#!/bin/bash
# Isolated test of an optional patch. CSV to stdout, diagnostics to stderr.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p ../build
work="$(mktemp -d ../build/test-init.XXXXXXXX)"
cleanup() {
    for path in "$work"/*; do
        if [[ -f "$path" || -S "$path" ]]; then /bin/unlink "$path"; fi
    done
    rmdir "$work"
}
trap cleanup EXIT
sdk="$(xcrun --sdk macosx --show-sdk-path)"
if [[ -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk ]]; then
    sdk=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
fi
patch -s -F 0 -p1 -o "$work/fair.c" source/cudart64_12_unix.c <fairshare.patch
patch -s -F 0 -p1 -o "$work/snapshot.c" "$work/fair.c" <init-snapshot.patch
common=(-Wall -Wextra -Werror -Isource -isysroot "$sdk" -mmacosx-version-min=26.0)
# Native race detection is separate from all x86_64 Rosetta performance samples.
clang "${common[@]}" -arch arm64 -fsanitize=thread -O1 -dynamiclib "$work/snapshot.c" -o "$work/tsan.so" -lpthread
clang "${common[@]}" -arch arm64 -fsanitize=thread -O1 init_snapshot_test.c -o "$work/test-tsan" -lpthread
(cd "$work" && TSAN_OPTIONS=halt_on_error=1 ./test-tsan ./tsan.so tsan 0)
for variant in fair snapshot; do
    clang "${common[@]}" -arch x86_64 -O2 -dynamiclib "$work/$variant.c" -o "$work/$variant.so" -lpthread
    codesign --force --sign - --options runtime "$work/$variant.so" >&2
    codesign --verify --strict "$work/$variant.so"
done
clang "${common[@]}" -arch x86_64 -O2 init_snapshot_test.c -o "$work/test" -lpthread
(
    cd "$work"
    echo 'variant,block,case,round,calls,query_ns_per_call,pair_completion_ns'
    for i in 1 2 3 4; do
        if (( i % 2 )); then variants=(fair snapshot); else variants=(snapshot fair); fi
        for variant in "${variants[@]}"; do
            ./test "./$variant.so" "$variant" "$i"
        done
    done
)
