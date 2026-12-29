"""Measure the time to prepare 46 modules on a copy of a previously populated cache.

Run this optional test only after a successful normal startup. It does not
start the Windows UI, connect to a scanner, or delete the original cache.
"""
from pathlib import Path
import hashlib
import os
import statistics
import subprocess
import tempfile
import time

APP = "Bambu Scan (macport).app"
REQUIREMENT = 'identifier "io.github.bambus1.macport" and cdhash H"b00f5644dc2923478e3a74626fb71ab8fbcc88f3"'
EXE_SHA = "99b983298a85a84d74a65d975ebfaf810dc5be1b6ab7a29f7007c69b4b72c8c1"
SUPPORT = Path.home() / "Library/Application Support/BambuScan"
PROGRAM = SUPPORT / "WinePrefix/drive_c/BambuScan"
CACHE = SUPPORT / "Cache/Metal"


def check():
    for parent in (Path("/Applications"), Path.home() / "Applications"):
        mac = parent / APP
        if mac.is_dir() and not mac.is_symlink() and subprocess.run(
            ["/usr/bin/codesign", "--verify", "--strict", "-R=" + REQUIREMENT, mac]
        ).returncode == 0:
            break
    else:
        raise SystemExit("Expected a verified macport 0.1.2 installation.")
    if hashlib.sha256((PROGRAM / "Bambu Scan.exe").read_bytes()).hexdigest() != EXE_SHA:
        raise SystemExit("Expected Bambu Scan 01.00.00.50.")
    if CACHE.resolve() != CACHE or any(p.is_symlink() for p in CACHE.rglob("*")):
        raise SystemExit("Cache contains a link. Aborting.")
    if len(list(CACHE.glob("*.binarchive"))) < 10:
        raise SystemExit("Run Bambu Scan once and wait for shader preparation to finish first.")
    return mac / "Contents/MacOS"


def run(bin_dir, limited):
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="s1-warm-") as tmp:
        folder = Path(tmp)
        socket = folder / "engine.sock"
        copy = folder / "cache"
        subprocess.run(["/bin/cp", "-cR", CACHE, copy], check=True)
        env = {k: v for k, v in os.environ.items() if not k.startswith("BAMBUSCAN_")}
        env.update(BAMBUSCAN_ENGINE_SOCK=str(socket), BAMBUSCAN_METAL_CACHE=str(copy),
                   BAMBUSCAN_WLAN_PROFILES=str(folder / "profiles"),
                   BAMBUSCAN_WLAN_PROFILES_DIR=str(folder / "profiles"), MTL_SHADER_VALIDATION="0")
        if limited:
            memory = os.sysconf("SC_PHYS_PAGES") * os.sysconf("SC_PAGE_SIZE")
            env["BAMBUSCAN_ASSUME_RAM_GB"] = str(max(1, min(16, memory >> 30)))
        started = time.monotonic()
        engine = subprocess.Popen(
            [bin_dir / "bambuscan-engine", "--socket", socket, "--cache-dir", copy],
            cwd=folder, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            while not socket.is_socket():
                if engine.poll() is not None or time.monotonic() - started > 10:
                    raise RuntimeError("Isolated Metal engine unavailable.")
                time.sleep(0.01)
            outcome = subprocess.run(
                [bin_dir / "bambuscan-ptx-compile", "--app-dir", PROGRAM, "--engine-socket", socket],
                cwd=folder, env=env, capture_output=True, timeout=90, check=True)
            elapsed = time.monotonic() - started
            if b"Prepared 46 CUDA modules; engine is ready." not in outcome.stdout:
                raise RuntimeError("Incomplete module preparation.")
            return elapsed
        finally:
            if engine.poll() is None:
                engine.terminate()
            engine.wait(timeout=10)


if __name__ == "__main__":
    binaries = check()
    samples = {"default": [], "limited": []}
    for order in ("default", "limited", "limited", "default") * 2:
        seconds = run(binaries, order == "limited")
        samples[order].append(seconds)
        print(f"{order} 46/46 {seconds:.3f} s", flush=True)
    for name, results in samples.items():
        print(f"{name} median {statistics.median(results):.3f} s")
