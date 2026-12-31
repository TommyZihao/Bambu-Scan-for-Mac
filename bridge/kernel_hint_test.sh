#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p ../build
work=$(mktemp -d ../build/hint.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
patch -s -F 0 -p1 -o "$work/fair.c" source/cudart64_12_unix.c <fairshare.patch
patch -s -F 0 -p1 -o "$work/hint.c" "$work/fair.c" <kernel-hint.patch
patch -s -F 0 -p1 -o "$work/indexed.c" "$work/hint.c" <ptx-index.patch
common=(-Wall -Wextra -Werror -Isource -I"$work" -mmacosx-version-min=26.0)
clang "${common[@]}" -arch arm64 -O1 -fsanitize=address,undefined -fno-sanitize-recover=all -DTEST_INDEX -DSOURCE='"indexed.c"' kernel_hint_test.c -o "$work/check"
"$work/check" >/dev/null
printf 'variant,registered,iteration,ns_per_launch\n'
for v in fair hint; do
    opts=(-DSOURCE='"fair.c"')
    if [[ "$v" == hint ]]; then opts=(-DTEST_INDEX -DSOURCE='"indexed.c"'); fi
    clang "${common[@]}" -arch x86_64 -O2 "${opts[@]}" kernel_hint_test.c -o "$work/$v"
done
for v in fair hint hint fair; do
    "$work/$v" | sed "s/^/$v,/"
done
