"""Time a synthetic point transform through an isolated macport 0.1.2 engine.

No scanner, scan data, GUI, Rust, Wine prefix or installed cache required.
Only the probe contacts the temporary engine. Outputs go under build/.
"""
import argparse
from collections import Counter, defaultdict
import csv
import hashlib
import math
import os
from pathlib import Path
import shutil
import statistics
import subprocess as sp
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
BRIDGE = ROOT / "bridge"
REQUIREMENT = 'identifier "io.github.bambus1.macport" and cdhash H"b00f5644dc2923478e3a74626fb71ab8fbcc88f3"'
PATCHES = {
    "fair": [],
    "indexed": ["kernel-hint", "ptx-index"],
    "writev": ["ipc-writev"],
    "reply": ["ipc-reply"],
    "duplex": ["ipc-writev", "ipc-reply"],
    "dense": ["contiguous"],
    "both": ["ipc-writev", "contiguous"],
    "cold": [],
    "narrow": ["contiguous", "narrow"],
    "narrow_writev": ["ipc-writev", "contiguous", "narrow"],
}
REFERENCE = ["fair", "arm", "cold", "arm_cold", "metal"]


def engine_path():
    for parent in (Path("/Applications"), Path.home() / "Applications"):
        app = parent / "Bambu Scan (macport).app"
        if app.is_dir() and not app.is_symlink() and sp.run(
                ["/usr/bin/codesign", "--verify", "--strict", "-R=" + REQUIREMENT, app]
        ).returncode == 0:
            return app / "Contents/MacOS/bambuscan-engine"
    raise SystemExit("Install macport 0.1.2 first.")


def build(folder, variants, counters=False):
    sdk = Path("/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk")
    if not sdk.is_dir():
        sdk = sp.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
    flags = ["-O2", "-Wall", "-Wextra", "-Werror", "-isysroot", sdk, "-mmacosx-version-min=26.0"]
    result = {}
    for name in variants:
        if name == "metal":
            path = folder/"native"
            sp.run(["clang++", *flags, "-std=c++17", "-fobjc-arc", "-arch", "arm64",
                    "-framework", "Foundation", "-framework", "Metal",
                    BRIDGE/"native_probe.mm", "-o", path], check=True)
            result[name] = path
            continue
        arch = "arm64" if name.startswith("arm") else "x86_64"
        cc = ["clang", *flags, "-arch", arch]
        probe = folder/("probe-" + arch)
        if not probe.exists():
            sp.run(cc + ["-I", BRIDGE/"source", BRIDGE/"metal_probe.c", "-o", probe], check=True)
        w = folder/name
        shutil.copytree(BRIDGE/"source", w)
        patches = ["fairshare", *PATCHES.get(name, [])]
        if name == "profile":
            shutil.copyfile(BRIDGE/"profile.h", w/"profile.h")
            patches.append("profile")
        if counters:
            patches.append("count")
        for patch in patches:
            sp.run(["patch", "-s", "-f", "-F", "0", "-p1", "-i", BRIDGE/(patch+".patch")], cwd=w, check=True)
        path = w/"cudart64_12.so"
        sp.run(cc + ["-dynamiclib", w/"cudart64_12_unix.c", "-lpthread", "-o", path,
                     "-Wl,-install_name,@rpath/cudart64_12.so"], check=True)
        sp.run(["codesign", "--force", "--sign", "-", "--options", "runtime", path], check=True)
        sp.run(["codesign", "--verify", "--strict", path], check=True)
        print(name, hashlib.sha256(path.read_bytes()).hexdigest(), flush=True)
        result[name] = path
    return result


def run_probe(engine, folder, variant, bridge, samples, reference, stderr=None, *, sustained=False, registry=False):
    # Start a fresh process per variant/run. The only persistent shader cache
    # for this experiment is in the private temporary directory.
    sock = folder/"engine.sock"
    if sock.exists():
        raise RuntimeError("Unexpected existing socket")
    env = {k: v for k, v in os.environ.items() if not k.startswith(
        ("BAMBUSCAN_", "DYLD_", "PTHREAD_MUTEX_", "S1_", "MTL_"))}
    if variant == "metal":
        return sp.check_output([bridge, str(samples)], cwd=folder, env=env, text=True, timeout=180)
    if registry:
        env["S1_PROBE_REGISTRY"] = "1"
    if reference:
        env["S1_REFERENCE"] = "1"
    if sustained:
        env["S1_SUSTAINED"] = "1"
    probe = folder/("probe-arm64" if variant.startswith("arm") else "probe-x86_64")
    env.update(S1_ISOLATED_PROBE="1", BAMBUSCAN_ENGINE_SOCK=str(sock),
               BAMBUSCAN_METAL_CACHE=str(folder/"cache"), BAMBUSCAN_WLAN_SOCK=str(folder/"wlan.sock"),
               BAMBUSCAN_WLAN_PROFILES=str(folder/"profiles"),
               BAMBUSCAN_WLAN_PROFILES_DIR=str(folder/"profiles"), MTL_SHADER_VALIDATION="0")
    if variant == "profile":
        env["S1_BRIDGE_TRACE_DIR"] = str(folder)
    if variant in ("cold", "arm_cold"):
        env["BAMBUSCAN_GPU_KEEPWARM"] = "0"
    with (folder/"engine.log").open("wb") as log:
        proc = sp.Popen([engine, "--socket", sock, "--cache-dir", folder/"cache"],
                        cwd=folder, stdout=log, stderr=log, env=env)
        try:
            deadline = time.monotonic() + 12
            while not sock.is_socket():
                if proc.poll() is not None or time.monotonic() >= deadline:
                    raise RuntimeError("Isolated engine startup failed")
                time.sleep(.01)
            env["BAMBUSCAN_REQUIRE_PRECOMPILED"] = "1"  # no auto-spawn in the client
            return sp.check_output([probe, bridge, str(samples)], cwd=folder, env=env,
                                   text=True, timeout=180, stderr=stderr)
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=8)
                except sp.TimeoutExpired:
                    proc.kill()
                    proc.wait()
            sock.unlink(missing_ok=True)


def parse_rows(raw, samples, reference, *, sustained=False):
    rows = defaultdict(list)
    for label, size, count, us in csv.reader(raw.splitlines()):
        value = float(us)
        if not math.isfinite(value) or value <= 0:
            raise RuntimeError("Invalid measurement")
        rows[label, int(size), int(count)].append(value)
    if sustained:
        expected = {(kind, 786432, steps) for kind in ("sustained_device", "sustained_stream")
                    for steps in (129, 513)}
        if set(rows) != expected:
            raise RuntimeError("Unexpected sustained workload")
    if (not sustained and len(rows) != (12 if reference else 46)) or any(len(vals) != samples for vals in rows.values()):
        raise RuntimeError(f"Incomplete run with {len(rows)} groups")
    return rows


def verify_counters(engine):
    # Independent positive control for the exact build used for GUI observations.
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="s1-counter-") as tmp:
        folder = Path(tmp)
        (folder/"cache").mkdir()
        (folder/"profiles").mkdir()
        library = build(folder, ["narrow"], counters=True)["narrow"]
        log = folder/"counts.txt"
        with log.open("wb") as f:
            output = run_probe(engine, folder, "narrow", library, 1, False, stderr=f)
        parse_rows(output, 1, False)
        counts = Counter(line[6:] for line in log.read_text().splitlines() if line.startswith("S1CNT "))
        # Each group has 4 warm-ups plus 1 measured sample. 88 dispatches per
        # iteration, 17 copy pairs, 8 of them eligible for the narrow path.
        for key, total in {"loaded": 1, "init": 1, "register_fatbin": 1,
                           "launch_kernel": 440, "memcpy_2d": 170, "coalesced": 80}.items():
            if counts[key] != total:
                raise RuntimeError(f"Expected {total} {key} events, saw {counts[key]}")
        print("PASS: counter control", dict(sorted(counts.items())))


def summaries(result, stats, variants, rounds):
    keys = sorted({key for key, _ in stats})
    units = [v + "_us" for v in variants]
    with (result/"rounds.csv").open("w", newline="") as f:
        out = csv.writer(f, lineterminator="\n")
        out.writerow(["round", "test", "size", "count", *units])
        for r in range(rounds):
            for key in keys:
                out.writerow([r + 1, *key, *[round(stats[key, v][r], 5) for v in variants]])
    with (result/"summary.csv").open("w", newline="") as f:
        out = csv.writer(f, lineterminator="\n")
        out.writerow(["test", "size", "count", *units])
        for key in keys:
            out.writerow([*key, *[round(statistics.median(stats[key, v]), 3) for v in variants]])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rounds", type=int, default=6, choices=range(1, 21))
    parser.add_argument("--samples", type=int, default=40)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--variants", nargs="+", choices=list(PATCHES),
                      default=[name for name in PATCHES if name not in ("narrow_writev", "indexed")])
    mode.add_argument("--reference", action="store_true",
                      help="Compare x86 and arm64 clients with a direct Metal reference.")
    mode.add_argument("--verify-counters", action="store_true",
                      help="Validate an instrumented library on a fixed workload without reporting timing.")
    mode.add_argument("--profile", action="store_true",
                      help="Check the timing build against the unmodified fair baseline.")
    mode.add_argument("--sustained", action="store_true",
                      help="Compare GPU keep-warm on and off under continuous queued work.")
    mode.add_argument("--registry", nargs="?", const="standard", choices=["standard", "sustained"],
                      help="Compare fair and indexed with 64 real Metal kernels, target registered last.")
    args = parser.parse_args()
    if args.registry:
        args.variants = ["fair", "indexed"]
        args.sustained = args.registry == "sustained"
    elif args.sustained:
        args.variants = ["fair", "cold"]
    if args.profile:
        args.variants = ["fair", "profile"]
    if args.verify_counters:
        verify_counters(engine_path())
        return
    if args.reference:
        args.variants = REFERENCE
    if not (1 <= args.samples <= 1000) or len(set(args.variants)) != len(args.variants):
        parser.error("Use 1–1000 samples and distinct variants.")
    engine = engine_path()
    base = ROOT/"build"
    base.mkdir(exist_ok=True)
    result = Path(tempfile.mkdtemp(prefix="metal-results-", dir=base))
    print("Results", result, flush=True)
    stats = defaultdict(list)
    expected = None
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="s1-probe-") as tmp, \
            (result/"raw.csv").open("w", newline="") as f:
        folder = Path(tmp)
        (folder/"cache").mkdir()
        (folder/"profiles").mkdir()
        binaries = build(folder, args.variants)
        raw = csv.writer(f, lineterminator="\n")
        raw.writerow(["variant", "round", "test", "size", "count", "us"])
        for r in range(args.rounds):
            names = args.variants[r % len(binaries):] + args.variants[:r % len(binaries)]
            for name in names:
                print(r+1, name, flush=True)
                output = run_probe(engine, folder, name, binaries[name], args.samples, args.reference,
                                   sustained=args.sustained, registry=args.registry)
                rows = parse_rows(output, args.samples, args.reference, sustained=args.sustained)
                if name == "profile":
                    from profile_report import verify_control
                    verify_control(folder, args.samples)
                if expected is None:
                    expected = set(rows)
                elif set(rows) != expected:
                    raise RuntimeError(f"Different workloads for {name}")
                for key, vals in rows.items():
                    raw.writerows([name, r+1, *key, v] for v in vals)
                    stats[key, name].append(statistics.median(vals))
                f.flush()
    summaries(result, stats, args.variants, args.rounds)
    print("PASS: output checks passed. Median of run medians in microseconds.")


if __name__ == "__main__":
    main()
