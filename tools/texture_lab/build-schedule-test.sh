#!/bin/bash
# Builds a standalone test EXE, never installs it into a Wine prefix.
set -euo pipefail
: "${MINGW_HEADERS:?Set MINGW_HEADERS to a MinGW-w64 include directory}"
: "${MINGW_LIB:?Set MINGW_LIB to an x86_64-w64-mingw32 library directory}"
umask 077
lab=$(cd "$(dirname "$0")" && pwd -P)
mkdir -p "$lab/../../build"
out=$(mktemp -d "$lab/../../build/omp-test.XXXXXXXX")
clang --no-default-config -target x86_64-w64-mingw32 -O2 -std=gnu11 -Wall -Wextra -Werror \
    -fno-builtin -Wno-cast-function-type -Wno-cpp -isystem "$MINGW_HEADERS" \
    -c "$lab/schedule_test.c" -o "$out/test.obj"
lld-link /nodefaultlib /entry:mainCRTStartup /subsystem:console /machine:x64 /timestamp:0 \
    /out:"$out/schedule_test.exe" "$out/test.obj" "$MINGW_LIB/libkernel32.a" "$MINGW_LIB/libuser32.a"
printf '%s/schedule_test.exe\n' "$out"
