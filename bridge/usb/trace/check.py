"""Check the synthetic process only. Its stderr must match the fixed schema."""
from concurrent.futures import ThreadPoolExecutor
import os
import re
import subprocess
import sys

TEST = sys.argv[1]
BASE = "tick elapsed_ms span_ms busy waits delivered queued pending"
ENDPOINT = ("tick dir ep submit rejected callback done bytes pending oldest_ms cancel "
            "aborted retry errors timeout stall offline")


def run(mode, opt="1", stderr=subprocess.PIPE):
    env = os.environ.copy()
    env.pop("S1_USB_TRACE", None)
    if opt is not None:
        env["S1_USB_TRACE"] = opt
    result = subprocess.run([TEST, mode], env=env, stdout=subprocess.PIPE, stderr=stderr,
                            check=True, timeout=9)
    return result.stderr or b""


def read(data):
    groups = {}
    assert b"2847579201" not in data and b"893827557" not in data
    for line in data.decode("ascii").splitlines():
        assert line.startswith("[S1_USB_TRACE] ")
        pairs = [item.split("=") for item in line.split()[1:]]
        values = {k: int(v) if v.isdigit() else v for k, v in pairs}
        keys = " ".join(k for k, _ in pairs)
        assert keys in ("tick elapsed_ms span_ms busy", BASE, ENDPOINT)
        assert all(re.fullmatch(r"[0-9]+", v) if k != "dir" else v in ("in", "out", "ctrl")
                   for k, v in pairs)
        tick = values["tick"]
        section = groups.setdefault(tick, {})
        name = values.get("dir", "summary")
        assert name not in section
        section[name] = values
    return list(groups.values())


def blocked():
    reader, writer = os.pipe()
    try:
        os.set_blocking(writer, False)
        for size in (4096, 1):
            try:
                while True:
                    os.write(writer, b"x" * size)
            except BlockingIOError:
                pass
        os.set_blocking(writer, True)
        run("blocked", stderr=writer)
    finally:
        os.close(reader)
        os.close(writer)


for switch in (None, "", "0", "true", "1 "):
    assert not run("off", switch)
assert not run("hotplug", None)
with ThreadPoolExecutor(3) as pool:
    normal = pool.submit(run, "normal")
    busy = pool.submit(run, "busy")
    stuck = pool.submit(blocked)
    snapshots = read(normal.result())
    skipped = read(busy.result())
    stuck.result()

first, pending, finished, idle = snapshots[:4]
assert len(first) == 4 and first["summary"]["delivered"] == 4
assert first["summary"]["pending"] == 1 and first["summary"]["queued"] == 0
assert first["summary"]["busy"] == 0
rx = first["in"]
assert [rx[k] for k in "ep submit callback done bytes pending cancel aborted retry errors".split()] == [
    1, 3, 3, 2, 1234, 1, 1, 2, 1, 0]
tx = first["out"]
assert tx["ep"] == 2 and tx["timeout"] == tx["stall"] == 1 and tx["errors"] == 2
assert first["ctrl"]["rejected"] == first["ctrl"]["offline"] == 1
assert pending["in"]["pending"] == 1 and pending["in"]["oldest_ms"] > rx["oldest_ms"]
assert pending["in"]["submit"] == pending["in"]["callback"] == 0
assert finished["in"]["bytes"] == 777 and finished["in"]["pending"] == 0
assert list(idle) == ["summary"] and idle["summary"]["pending"] == 0
assert skipped[0]["summary"]["busy"] == 1 and skipped[1]["in"]["bytes"] == 1234
assert skipped[1]["summary"]["span_ms"] >= 1800
print("USB trace passed: opt-in, hotplug, retries, errors, pending/idle, contention, blocked stderr.")
