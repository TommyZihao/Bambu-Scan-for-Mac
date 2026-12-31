#!/bin/bash
# Build only. Never install into a Wine prefix or a distributed app.
set -euo pipefail
umask 077
: "${S1_MACPORT_SOURCE:?Set S1_MACPORT_SOURCE to the macport checkout}"
: "${MINGW_HEADERS:?Set MINGW_HEADERS to the MinGW-w64 include directory}"
: "${MINGW_LIB:?Set MINGW_LIB to the x86_64-w64-mingw32 import library directory}"
src=$(cd "$S1_MACPORT_SOURCE/wine-dlls" && pwd -P)
lab=$(cd "$(dirname "$0")" && pwd -P)
mkdir -p "$lab/../../build"
out=$(mktemp -d "$lab/../../build/texture-test.XXXXXXXX")
cd "$out"
verify() { [[ "$(shasum -a 256 "$1" | cut -d' ' -f1)" == "$2" ]]; }
verify "$src/vcomp140/vcomp140.c" 61cdbe5e3948bf6abae3e0a2ba2cf7bdd20847fd2d4611e8eb1dfe68384817b2
verify "$src/vcomp140/vcomp140.def" 46c099140840c88e36e8dc8b09435d68ac03d3817387f781ed20b6d9f68bd74b
verify "$src/cudart64_12/patch_wine_builtin.py" 767b9f86a07a60d84b57f55e7c4fa2beca235f955bb949df59310df683b13578
cp "$lab/phase.c" cpu.c
cp "$src/vcomp140/vcomp140.c" .
printf 'LIBRARY vcomp.dll\nEXPORTS\n    omp_set_num_threads\n' > orig.def
llvm-dlltool -m i386:x86-64 -d orig.def -l orig.a
sed 's/omp_set_num_threads = vcomp.omp_set_num_threads/omp_set_num_threads = team_default/' \
    "$src/vcomp140/vcomp140.def" > cpu.def
grep -q '^ *omp_set_num_threads = team_default$' cpu.def
clang --no-default-config -target x86_64-w64-mingw32 -O2 -std=gnu11 -Wall -Wextra -Werror \
    -fno-builtin -Wno-cast-function-type -Wno-cpp -isystem "$MINGW_HEADERS" -c cpu.c -o cpu.obj
lld-link /dll /nodefaultlib /noentry /def:cpu.def /subsystem:windows /machine:x64 /timestamp:0 \
    /out:vcomp140.dll cpu.obj orig.a "$MINGW_LIB/libuser32.a" "$MINGW_LIB/libkernel32.a" \
    "${MINGW_CRT:-$MINGW_LIB/libmsvcrt.a}"
# LLD's DOS header may be shorter than the one in the upstream GCC build.
python3 -B - "$src/cudart64_12/patch_wine_builtin.py" <<'PY'
from pathlib import Path
import runpy, struct, sys
p = Path('vcomp140.dll')
data = bytearray(p.read_bytes())
pe = struct.unpack_from('<I', data, 0x3c)[0]
if pe < 0x60 or data[pe:pe+4] != b'PE\0\0':
    raise ValueError('Unexpected Wine PE header')
data[0x40:0x60] = b'Wine builtin DLL'.ljust(32, b'\0')
pos = pe + 24 + 64
total = runpy.run_path(sys.argv[1])['compute_pe_checksum'](data, pos)
struct.pack_into('<I', data, pos, total)
p.write_bytes(data)
PY
printf '%s/vcomp140.dll\n' "$(pwd -P)"
