#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Offline, isolated rebuild of one Wine 11.0 Unix module. Never installs it.
set -euo pipefail
umask 077
export LC_ALL=C
unset CDPATH
fail() { printf '%s\n' "$*" >&2; exit 1; }

[[ $# == 1 || $# == 2 ]] || fail "Usage: $0 NEW_OUTPUT_DIR [wine-11.0.tar.xz]"
here=$(cd "$(dirname "$0")" && pwd -P)
archive=${2:-"$here/wine-11.0.tar.xz"}
[[ "$archive" == /* ]] || archive="$PWD/$archive"
digest=c07a6857933c1fc60dff5448d79f39c92481c1e9db5aa628db9d0358446e0701
[[ -f "$archive" && ! -L "$archive" ]] || fail 'Provide a regular wine-11.0.tar.xz file.'
[[ ! -e "$1" && ! -L "$1" && "$1" != -* ]] || fail 'Choose a new output directory.'
/bin/mkdir -m 700 "$1"
out=$(cd "$1" && pwd -P)
scratch=$(/usr/bin/mktemp -d "$out/.build-XXXXXXXX")
trap '/bin/rm -rf -- "$scratch"' EXIT
trap 'exit 1' HUP INT TERM
cd "$scratch"
/bin/mkdir source work work/tmp
# Stage regular files from an allowlist, without xattrs, aliases or build logs.
/bin/cat "$archive" > source/wine-11.0.tar.xz
printf '%s  source/wine-11.0.tar.xz\n' "$digest" | /usr/bin/shasum -a 256 -c - ||
    fail 'Unexpected Wine source hash. Stopped before extracting.'
for name in build.sh physical-budget.patch test.c README.md LICENSE COPYING.LIB; do
    [[ -f "$here/$name" && ! -L "$here/$name" ]] || fail "Invalid input: $name"
    /bin/cat "$here/$name" > "source/$name"
done
/bin/chmod 644 source/*
/bin/chmod 755 source/build.sh source
( cd source && /usr/bin/shasum -a 256 * >SHA256SUMS && /bin/chmod 644 SHA256SUMS )

bison=${S1_BISON_ROOT:-/opt/homebrew/opt/bison}
[[ "$bison" == /* && -x "$bison/bin/bison" && -d "$bison/share/bison" ]] ||
    fail 'Set S1_BISON_ROOT to an absolute GNU Bison 3.8.2 installation path.'
for tool in llvm/bin/clang lld/bin/ld.lld make/bin/gmake; do
    [[ -x "/opt/homebrew/opt/$tool" ]] || fail "Missing /opt/homebrew/opt/$tool"
done
export PATH="$bison/bin:/opt/homebrew/opt/llvm/bin:/opt/homebrew/opt/lld/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export BISON_PKGDATADIR="$bison/share/bison"
export TMPDIR="$scratch/work/tmp"
sdk=${S1_SDKROOT:-$(/usr/bin/xcrun --sdk macosx26.5 --show-sdk-path)}
[[ "$sdk" == /* && -d "$sdk" ]] || fail 'Set S1_SDKROOT to an absolute macOS 26 SDK path.'
export SDKROOT="$sdk"
export CC='/usr/bin/clang -arch x86_64' CXX='/usr/bin/clang++ -arch x86_64'
export CFLAGS='-O2 -mmacosx-version-min=14.0' MACOSX_DEPLOYMENT_TARGET=14.0
# SDK 27+ can otherwise cause an unconditional reference to macOS 27's pipe2.
export ac_cv_func_pipe2=no
unset MAKEFLAGS MAKEFILES MFLAGS CONFIG_SITE LDFLAGS CPPFLAGS CXXFLAGS C_INCLUDE_PATH CPATH LIBRARY_PATH
/usr/bin/tar -xf source/wine-11.0.tar.xz
for name in LICENSE COPYING.LIB; do /usr/bin/cmp "source/$name" "wine-11.0/$name"; done
extract_function() {
    /usr/bin/awk '/^static void get_performance_info\( SYSTEM_PERFORMANCE_INFORMATION \*info \)/ {copy=1} copy {print} copy && /^}/ {exit}' wine-11.0/dlls/ntdll/unix/system.c
}
extract_function > work/before.inc
/usr/bin/patch -s -F 0 -p1 -d wine-11.0 < source/physical-budget.patch
extract_function > work/after.inc
cd work
/usr/bin/clang -arch x86_64 -O2 -Wall -Wextra -Werror -I. ../source/test.c -o test
./test
printf 'Configuring Wine 11.0, then building dlls/ntdll/ntdll.so only…\n'
../wine-11.0/configure --build=x86_64-apple-darwin26.0.0 --host=x86_64-apple-darwin26.0.0 \
    --enable-win64 --without-x --without-freetype --without-fontconfig --without-alsa \
    --without-pulse --without-dbus --without-cups --without-gphoto --without-gstreamer \
    --without-gnutls --without-netapi --without-opencl --without-opengl --without-sane \
    --without-usb --without-vulkan --without-wayland --without-pcap --without-pcsclite \
    --without-sdl --without-udev --without-krb5 --without-oss --without-capi --without-inotify \
    >configure.log 2>&1 || { tail -40 configure.log >&2; exit 1; }
grep -q '^/\* #undef HAVE_PIPE2 \*/' include/config.h || fail 'Unexpected HAVE_PIPE2.'
grep -q '^#define HAVE_MACH_MACH_H 1' include/config.h || fail 'No Mach statistics.'
gmake -j8 dlls/ntdll/ntdll.so >compile.log 2>&1 || { tail -40 compile.log >&2; exit 1; }
/bin/cat dlls/ntdll/ntdll.so > ntdll.so
/bin/chmod 755 ntdll.so
[[ "$(/usr/bin/lipo -archs ntdll.so)" == x86_64 ]] || fail 'Expected x86_64.'
/usr/bin/vtool -show-build ntdll.so >build.txt
grep -Eq '^[[:space:]]+sdk 26\.' build.txt || fail 'Use the macOS 26 SDK.'
grep -Eq '^[[:space:]]+minos 14\.0$' build.txt || fail 'Unexpected deployment target.'
/usr/bin/nm -um ntdll.so >imports
grep -Eq ' _pipe ' imports || fail 'Missing pipe fallback.'
if grep -q ' _pipe2' imports; then fail 'macOS 27-only pipe2 import.'; fi
/usr/bin/nm -gU ntdll.so >exports
for symbol in _NtQuerySystemInformation ___wine_main; do
    grep -q " $symbol$" exports || fail "Missing export $symbol"
done
/usr/bin/otool -L ntdll.so | /usr/bin/awk '
    NR==1 {next}
    $1=="@rpath/ntdll.so" || $1=="/usr/lib/libSystem.B.dylib" {next}
    $1 ~ /^\/System\/Library\/Frameworks\/(IOKit|CoreFoundation|CoreServices)\.framework\// {next}
    {print "Unexpected dependency: " $1; exit 1}'
/usr/bin/strings ntdll.so >text.txt
grep -qx S1_PHYSICAL_BUDGET text.txt || fail 'Budget switch missing.'
if grep -Eq '/Users/|/private/var/folders/|/opt/homebrew/' text.txt; then fail 'Local path in module.'; fi
/usr/bin/codesign --force --sign - --identifier local.s1scan.wine.ntdll --timestamp=none --options runtime ntdll.so
/usr/bin/codesign --verify --strict ntdll.so
/usr/bin/shasum -a 256 ntdll.so
/bin/mv ../source "$out/source"
/bin/mv ntdll.so "$out/ntdll.so"
printf 'Built %s/ntdll.so and %s/source/\n' "$out" "$out"
