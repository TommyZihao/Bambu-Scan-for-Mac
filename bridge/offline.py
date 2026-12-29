"""Run two bridge builds offline, using temporary Mach-O files and private Unix sockets."""
import argparse
import csv
import hashlib
import io
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

from report import summarize

ROOT = Path(__file__).resolve().parent
ORDER = ("original", "fair", "fair", "original")
HEADER = {
    "contention": ["build", "run", "sync", "round", "query_ms", "burst_ms"],
    "regression": ["build", "run", "operation", "batch", "count", "ns_per_call"],
}
OUTPUT = {"contention": "offline-contention.csv", "regression": "uncontended.csv"}


def run(argv, directory, env):
    result = subprocess.run(argv, cwd=directory, env=env, capture_output=True,
                            text=True, timeout=55)
    if result.returncode or "[cudart]" in result.stderr:
        raise SystemExit(f"Failed ({result.returncode}) {argv[0]}\n"
                         f"{result.stderr}\n{result.stdout}")
    return result.stdout


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--save", action="store_true", help="replace the two offline sample CSVs")
    parser.add_argument("--check-timing", action="store_true",
                        help="also test the controlled fairness bound on an idle host")
    args = parser.parse_args()
    data = {case: [] for case in HEADER}
    with TemporaryDirectory(dir=ROOT, prefix="test.") as scratch:
        tmp = Path(scratch)
        env = os.environ.copy()
        for key in list(env):
            if key.startswith(("BAMBUSCAN_", "PTHREAD_MUTEX_")):
                del env[key]
        env["BAMBUSCAN_CUDA_TRACE"] = "1"
        run(["./build.sh", "--pair", tmp.name], ROOT, env)
        abi = []
        for variant in ("original", "fair"):
            lib = variant + ".so"
            run(["lipo", "-verify_arch", "x86_64", lib], tmp, env)
            run(["codesign", "--verify", "--strict", lib], tmp, env)
            export_names = run(["nm", "-gU", lib], tmp, env).splitlines()
            if [r.split()[-1] for r in export_names] != ["___wine_unix_call_funcs"]:
                raise SystemExit("Unexpected public Unix ABI")
            abi.append(run(["otool", "-L", lib], tmp, env).splitlines()[1:])
            print(variant, hashlib.sha256((tmp / lib).read_bytes()).hexdigest())
        if abi[0] != abi[1]:
            raise SystemExit("Different install names or library dependencies")
        for case in HEADER:
            run(["clang", "-std=gnu11", "-arch", "x86_64", "-O2", "-Wall", "-Wextra",
                 "-Werror", "-Isource", case + ".c", "-o", str(tmp / case)], ROOT, env)
        for number, variant in enumerate(ORDER, start=1):
            for case in ("regression", "contention"):
                output = run(["./" + case, "./" + variant + ".so"], tmp, env)
                for row in csv.reader(io.StringIO(output)):
                    if len(row) + 2 != len(HEADER[case]):
                        raise SystemExit("Unexpected measurement format")
                    data[case].append([variant, str(number), *row])
            print(f"{number}/4 {variant}: PASS")
        rows = {case: [dict(zip(HEADER[case], row)) for row in records]
                for case, records in data.items()}
        summarize(rows["contention"], rows["regression"], args.check_timing)
        if args.save:
            for case, rows in data.items():
                path = tmp / OUTPUT[case]
                with path.open("w", newline="") as f:
                    out = csv.writer(f, lineterminator="\n")
                    out.writerow(HEADER[case])
                    out.writerows(rows)
                path.replace(ROOT / path.name)


if __name__ == "__main__":
    main()
