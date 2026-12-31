#!/bin/bash
# Optional macOS / Wine integration test. No production Wine prefix or scanner.
set -euo pipefail
cd "$(dirname "$0")/.."
wr=${1:?Pass the absolute path of a verified macport Wine runtime}
[[ "$wr" == /* && -x "$wr/bin/wine" && -x "$wr/bin/wineserver" ]]
umask 077
work=$(mktemp -d /private/tmp/s1-path.XXXXXXXX)
export WINEPREFIX="$work/prefix" WINEDEBUG=-all WINEARCH=win64
export WINEDLLOVERRIDES='wineusb.sys=d;wineusb=d;usbd.sys=d;winusb=d;winemenubuilder.exe=d;mscoree=d;mshtml=d'
cleanup() {
    "$wr/bin/wineserver" -w || return 1
    rm -rf -- "$work"
}
trap cleanup EXIT
cp tests/PathProbe.c "$work/probe.c"
cd "$work"
mkdir -p prefix/drive_c prefix/dosdevices empty
ln -s ../drive_c prefix/dosdevices/c:
ln -s "$work/empty" prefix/dosdevices/z:
printf 'LIBRARY kernel32.dll\nEXPORTS\nGetACP\nGetFileAttributesA\nGetFileAttributesW\nWideCharToMultiByte\nExitProcess\nGetStdHandle\nWriteFile\n' > k.def
/opt/homebrew/opt/llvm/bin/llvm-dlltool -m i386:x86-64 -d k.def -l k.lib
clang --target=x86_64-windows-msvc -O2 -fno-stack-protector -c probe.c -o probe.obj
lld-link /entry:start /subsystem:console /nodefaultlib probe.obj k.lib /out:prefix/drive_c/probe.exe
for name in Project_001 c中文名 '中文 手柄01' '手柄🎮';do mkdir -p "prefix/drive_c/Projects/tmp/$name";touch "prefix/drive_c/Projects/tmp/$name/project.bsp";done
export LANG=C.UTF-8 LC_ALL=C.UTF-8 LC_CTYPE=C.UTF-8
probe() {
    local got
    got=$("$wr/bin/wine" 'C:\probe.exe')
    printf 'ACP and path results: %s\n' "$got"
    [[ "$got" == "$1 " ]]
}
probe '1252 0 1 1 1'
LC_ALL='' LC_CTYPE=zh_CN.UTF-8 probe '936 0 0 0 1'
probe '1252 0 1 1 1'
