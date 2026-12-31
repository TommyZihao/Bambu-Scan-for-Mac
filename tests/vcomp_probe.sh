#!/bin/bash
# Optional integration probe on macOS. Pass a verified Wine runtime, never a user prefix.
set -euo pipefail
cd "$(dirname "$0")/.."
wr=${1:?Pass an absolute path to a verified Wine runtime}
[[ "$wr" == /* && -x "$wr/bin/wine" && -x "$wr/bin/wineserver" ]]
umask 077
work=$(mktemp -d /private/tmp/s1-vcomp.XXXXXXXX)
export MVK_CONFIG_LOG_LEVEL=0 WINEPREFIX="$work/prefix" WINEDEBUG=-all WINEARCH=win64
export WINEDLLOVERRIDES='wineusb.sys=d;wineusb=d;usbd.sys=d;winusb=d;winemenubuilder.exe=d;mscoree=d;mshtml=d;vcomp=b'
cleanup() {
    "$wr/bin/wineserver" -w || return 1
    rm -rf -- "$work"
}
trap cleanup EXIT
cp tests/VcompProbe.c "$work/probe.c"
cd "$work"
mkdir -p prefix/drive_c prefix/dosdevices empty
ln -s ../drive_c prefix/dosdevices/c:
ln -s "$work/empty" prefix/dosdevices/z:
printf '%s\n' 'LIBRARY kernel32.dll' EXPORTS ExitProcess QueryPerformanceCounter QueryPerformanceFrequency GetStdHandle WriteFile > k.def
printf '%s\n' 'LIBRARY vcomp.dll' EXPORTS _vcomp_fork _vcomp_for_dynamic_init _vcomp_for_dynamic_next _vcomp_barrier omp_set_num_threads omp_get_num_threads omp_get_thread_num > v.def
for lib in k v; do
    /opt/homebrew/opt/llvm/bin/llvm-dlltool -m i386:x86-64 -d "$lib.def" -l "$lib.lib"
done
clang --target=x86_64-windows-msvc -O2 -Wall -Wextra -Werror -fno-stack-protector -c probe.c -o probe.obj
lld-link /entry:start /subsystem:console /nodefaultlib probe.obj k.lib v.lib /out:prefix/drive_c/probe.exe
for run in 1 2 3; do
    us=$("$wr/bin/wine" 'C:\probe.exe')
    [[ "$us" =~ ^[0-9]+$ ]]
    printf 'coverage OK, nested serial 2097152 chunks in %s us\n' "$us"
done
