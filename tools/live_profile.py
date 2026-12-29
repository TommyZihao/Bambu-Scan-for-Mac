"""Opt-in, one-session bridge profiling. Never closes an app or activates a scanner."""
import argparse
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess as sp
import sys
import tempfile
import time

from metal_probe import ROOT, build, engine_path, parse_rows, run_probe
from profile_report import Timeline, report, verify_control, timeline_html
from scan_windows import read_windows

BASE = Path.home() / "Library/Application Support/BambuScan"
BINARY = BASE / "WinePrefix/drive_c/BambuScan/Bambu Scan.exe"
ORIGINAL = "99caf1c3b50991bde7b99cea098ae2823e9719202aa7cf387c0db34984501dd7"
WINDOWS = "99b983298a85a84d74a65d975ebfaf810dc5be1b6ab7a29f7007c69b4b72c8c1"
BRIDGE_PATH = Path("lib/wine/x86_64-unix/cudart64_12.so")
LIVE = ROOT / "build"


def check_digest(path, expected):
    if path.resolve() != path or hashlib.sha256(path.read_bytes()).hexdigest() != expected:
        raise RuntimeError(f"文件版本或路径与测试配置不符，已停止。{path.name}")


def busy():
    rows = sp.check_output(["/bin/ps", "-axww", "-o", "uid=,comm="], text=True)
    for line in rows.splitlines():
        who, _, name = line.strip().partition(" ")
        if who != str(os.geteuid()):
            continue
        command = name.strip().replace("\\", "/")
        if command.endswith(("/BambuScanLauncher", "/Bambu Scan.exe", "/bambuscan-engine")):
            return True
        if "S1ScanHelper/" in command and command.endswith("/wineserver"):
            return True
        if "Bambu Scan (macport).app/" in command and command.endswith("/wineserver"):
            return True
        if "/s1-session-" in command and command.endswith("/wineserver"):
            return True
    return False


def prepare(session):
    engine = engine_path()
    app = engine.parents[2]
    source = app / "Contents/Resources/wine"
    check_digest(source/BRIDGE_PATH, ORIGINAL)
    check_digest(BINARY, WINDOWS)
    if shutil.disk_usage(session).free < 2_000_000_000:
        raise RuntimeError("请为独立运行副本和计时文件预留至少 2 GB。")
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="s1-profile-") as tmp:
        work = Path(tmp)
        for name in ("cache", "profiles"):
            (work/name).mkdir()
        library = build(work, ["profile"])["profile"]
        raw = run_probe(engine, work, "profile", library, 1, False)
        parse_rows(raw, 1, False)
        verify_control(work, 1)
        expected = hashlib.sha256(library.read_bytes()).hexdigest()
        runtime = session/"wine"
        sp.run(["/bin/cp", "-cRp", source, runtime], check=True)
        target = runtime/BRIDGE_PATH
        check_digest(target, ORIGINAL)
        target.unlink()
        shutil.copy2(library, target)
        check_digest(target, expected)
        check_digest(source/BRIDGE_PATH, ORIGINAL)
        sp.run(["/usr/bin/codesign", "--verify", "--strict", target], check=True)
        if not os.access(runtime/"bin/wine", os.X_OK):
            raise RuntimeError("独立 Wine 副本不完整。")
    (session/"samples").mkdir(mode=0o700)
    return app


def render(session, windows, launched, done):
    paths = sorted((session/"samples").glob("bridge-*.s1trace"))
    if not paths:
        return
    for w in windows:
        if w.start_ns < launched or w.paused_ns is None or (w.start_ns, w.end_ns) in done:
            continue
        data = Timeline(w)
        data.ingest(paths)
        if data.first is None or data.first > w.end_ns or data.last < w.start_ns:
            continue
        folder = Path(tempfile.mkdtemp(prefix=f"scan-{len(done)+1:02d}-", dir=session))
        message = report(data)
        (folder/"report.md").write_text("# S1 实测记录\n\n" + message + "\n", encoding="utf-8")
        data.export(folder/"frames.csv")
        (folder/"timeline.html").write_text(timeline_html(data), encoding="utf-8")
        print(message, "\n报告目录", folder, flush=True)
        done.add((w.start_ns, w.end_ns))


class Stops:
    """Watch only new bytes for UI transitions. Parse the plugin logs after a stop."""
    def __init__(self, path):
        self.path, self.offset, self.key, self.tail = path, 0, None, b""

    def changed(self):
        try:
            if self.path.resolve() != self.path:
                return False
            with self.path.open("rb") as f:
                st = os.fstat(f.fileno())
                key = st.st_dev, st.st_ino
                if self.key != key or st.st_size < self.offset:
                    self.key, self.offset, self.tail = key, 0, b""
                f.seek(max(self.offset, st.st_size - (4 << 20)))
                chunk = self.tail + f.read(4 << 20)
                self.offset = f.tell()
        except OSError:
            return False
        head, _, tail = chunk.rpartition(b"\n")
        self.tail = tail[-128:]
        return bool(re.search(rb"Scan status changed from 7 to (?!7\b)\d+", head))


def watch(session, launched):
    done = set()
    stops = Stops(BASE/"Logs/wine.log")
    stops.changed()  # Ignore the previous session. New scans are also filtered by time.
    running = loaded = False
    last_exit = None
    retry = 0
    while True:
        if busy():
            running = True
            last_exit = None
        elif running:
            if last_exit is None:
                last_exit = time.monotonic()
            elif time.monotonic() - last_exit > 5:
                break
        elif time.time_ns() > launched + 90_000_000_000:
            raise RuntimeError("启动超时。请检查 macport 窗口，工具没有关闭任何进程。")
        if not loaded and any((session/"samples").glob("bridge-*.s1trace")):
            loaded = True
            print("临时计时库已加载。设备在线后请手持扫描，暂停后等待报告。", flush=True)
        if stops.changed():
            retry = 3
        if loaded and retry:
            time.sleep(.5)
            render(session, read_windows(BASE), launched, done)
            retry -= 1
        time.sleep(1)
    if loaded:
        render(session, read_windows(BASE), launched, done)
    if not done:
        print("未找到同一时段的暂停扫描和计时数据。没有用旧记录替代。")
    if not busy():
        shutil.rmtree(session/"wine")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--recent", action="store_true", help="Read the most recent input log only.")
    group.add_argument("--prepare", action="store_true", help="Verify a disposable Wine copy. Do not launch.")
    group.add_argument("--start", action="store_true", help="Launch one instrumented session and watch pauses.")
    group.add_argument("--report", type=Path, metavar="SESSION", help="Read a local session again.")
    args = parser.parse_args()
    os.umask(0o077)
    if args.recent:
        windows = read_windows(BASE)
        if not windows:
            raise RuntimeError("没有可读的激光帧。")
        data = Timeline(windows[-1])
        print(report(data, with_trace=False))
        LIVE.mkdir(exist_ok=True)
        if LIVE.resolve() != LIVE:
            raise RuntimeError("构建目录含重定向。")
        folder = Path(tempfile.mkdtemp(prefix="s1-recent-", dir=LIVE))
        (folder/"timeline.html").write_text(timeline_html(data), encoding="utf-8")
        print("时间线", folder/"timeline.html")
        return
    if args.report:
        session = args.report.resolve()
        if session.parent != LIVE or not session.name.startswith("s1-session-"):
            raise RuntimeError("请指定本工具生成的本机计时目录。")
        launched = int((session/"started").read_text())
        done = set()
        render(session, read_windows(BASE), launched, done)
        if not done:
            raise RuntimeError("没有与本次计时匹配的暂停区间。")
        return
    if args.start and busy():
        raise RuntimeError("检测到 Bambu Scan 正在运行。请先保存项目并正常退出，再启动本次计时。")
    LIVE.mkdir(exist_ok=True)
    if LIVE.resolve() != LIVE:
        raise RuntimeError("构建目录含重定向。")
    session = Path(tempfile.mkdtemp(prefix="s1-session-", dir=LIVE))
    opened = False
    try:
        app = prepare(session)
        if args.prepare:
            print("独立副本、校验值、签名、GPU 计算和计数对照均通过。未启动 Bambu Scan。")
            return
        if busy():
            raise RuntimeError("Bambu Scan 已启动，未开启第二个实例。")
        print("本次记录保存在", session, flush=True)
        launched = time.time_ns()
        (session/"started").write_text(str(launched))
        opened = True
        sp.run(["/usr/bin/open", "--env", "BAMBUSCAN_ASSUME_RAM_GB=16",
                "--env", f"BAMBUSCAN_WINE_ROOT={session/'wine'}",
                "--env", f"S1_BRIDGE_TRACE_DIR={session/'samples'}", app], check=True)
        print("正在等待计时组件加载。请保持终端开启，保存后正常退出 Bambu Scan 即可结束。", flush=True)
        watch(session, launched)
    finally:
        if not opened:
            shutil.rmtree(session)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, RuntimeError, sp.SubprocessError) as error:
        sys.exit(str(error))
    except KeyboardInterrupt:
        sys.exit("已停止监听。未关闭 Bambu Scan。")
