"""Optional offline PTX layout comparison. No output of application code or names."""
import argparse
import hashlib
import os
from pathlib import Path
import re
import runpy
import subprocess as sp
import tempfile

ROOT = Path(__file__).resolve().parent
AUDIT = "949102ab9ccebfec78514d53bd50122b32dad9a2f808ea81b2096763506283c4"


def prepare(work):
    source = ROOT / "source/cudart64_12_unix.c"
    for patch, dest in [("fairshare", "fair.c"), ("kernel-hint", "hint.c"), ("ptx-index", "indexed.c")]:
        with (ROOT / (patch + ".patch")).open("rb") as stream:
            sp.run(["patch", "-s", "-F", "0", "-p1", "-o", work / dest, source],
                   stdin = stream, cwd=work, check=True)
        source = work / dest
    code = (work / "fair.c").read_text()
    func = re.search(r"static void parse_kernel_params_from_ptx\(.*?\n}", code, re.S)
    if not func:
        raise RuntimeError("Missing baseline parser")
    (work / "baseline.inc").write_text(func.group().replace("parse_kernel_params_from_ptx", "baseline_parse"))
    sp.run(["/usr/bin/clang", "-arch", "x86_64", "-O2", "-Wall", "-Wextra", "-Werror",
            "-I", ROOT / "source", "-I", work, ROOT / "layout_probe.c", "-o", work / "probe"], check=True)


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("app", type=Path, help="Local directory containing the installed Windows DLLs")
    args = cli.parse_args()
    audit = Path(os.environ["S1_MACPORT_SOURCE"]) / "tools/ptx_audit.py"
    if hashlib.sha256(audit.read_bytes()).hexdigest() != AUDIT:
        raise SystemExit("Unexpected macport audit script")
    api = runpy.run_path(str(audit))
    report = (ROOT.parent / "docs/METAL.md").read_text()
    modules = sorted(set(re.findall(r"^\| `(\w+)` \| `mod_.*?\.ptx", report, re.M)))
    if len(modules) != 10:
        raise SystemExit("Unexpected reference corpus")
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        prepare(work)
        print("round,entries,params,indexed,baseline_ns,candidate_ns", flush=True)
        total = 0
        checked = 0
        with sp.Popen([work / "probe"], stdin=sp.PIPE) as proc:
            for name in modules:
                for fb in api["extract_fatbins_from_binary"](args.app / (name + ".dll"), "/opt/homebrew/bin/lz4"):
                    ptx = [e for e in fb["entries"] if e["kind"] == 1]
                    if not ptx:
                        continue
                    text = max(ptx, key=lambda e:e["arch"])["ptx_text"]
                    entries = sorted(api["extract_kernel_names_only"](text)[0])
                    if not entries:
                        continue
                    total += len(entries)
                    checked += 1
                    raw = text.encode()
                    proc.stdin.write(f"{len(entries)} {len(raw)}\n".encode())
                    proc.stdin.write(raw)
                    proc.stdin.write(("\n".join(entries)+"\n").encode())
            proc.stdin.close()
            if proc.wait():
                raise SystemExit("Parameter check failed")
            if (checked, total) != (37, 411):
                raise SystemExit("Unexpected kernel count for the pinned Bambu Scan corpus")


if __name__ == "__main__":
    main()
