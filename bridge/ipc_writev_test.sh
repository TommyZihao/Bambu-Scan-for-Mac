#!/bin/bash
# Compile the candidate in isolation, without using the installed bridge.
set -euo pipefail
cd "$(dirname "$0")"
python3 - <<'PY'
import platform
import shutil
import subprocess
import tempfile
from pathlib import Path

root = Path.cwd()
with tempfile.TemporaryDirectory(prefix="build.writev.", dir=root) as scratch:
    work = Path(scratch)
    shutil.copyfile(root / "source/bambuscan_unix_ipc.h", work / "bambuscan_unix_ipc.h")
    for name in ("ipc-writev.patch", "ipc-reply.patch"):
        with (root / name).open("rb") as patch:
            subprocess.run(["patch", "-s", "-F", "0", "-p1"], cwd=work, stdin=patch, check=True)
    for arch in dict.fromkeys([platform.machine(), "x86_64"]):
        print("Offline IPC tests:", arch, flush=True)
        subprocess.run(["clang", "-arch", arch, "-std=gnu11", "-O2", "-Wall", "-Wextra", "-Werror",
                        "-I.", "-I../source", "../ipc_writev_test.c", "-o", "ipc-test", "-lpthread"],
                       cwd=work, check=True)
        subprocess.run(["./ipc-test"], cwd=work, check=True, timeout=25)
PY
