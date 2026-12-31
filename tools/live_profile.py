# Adapted from bambu-scan-macport 45c2818 (MIT, see bridge/LICENSE).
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
from profile_report import RECORD, Timeline, ingest_timelines, report, verify_control, timeline_html
from scan_windows import read_windows

BASE = Path.home() / "Library/Application Support/BambuScan"
BINARY = BASE / "WinePrefix/drive_c/BambuScan/Bambu Scan.exe"
ORIGINAL = "99caf1c3b50991bde7b99cea098ae2823e9719202aa7cf387c0db34984501dd7"
WINDOWS = "99b983298a85a84d74a65d975ebfaf810dc5be1b6ab7a29f7007c69b4b72c8c1"
BRIDGE_PATH = Path("lib/wine/x86_64-unix/cudart64_12.so")
LIVE = ROOT / "build"

# Pin the two verified non-CUDA components from 1.5.1 build 16. Never run a
# loader or a program from a user-writable cache. The base remains macport.
TUNED_HASHES = (
    "0719c3ea11f383d572097a7998a0ca32f9bc5c0fb7b4bca0f4a450c237eb0025",
    "451b008e7cd480b03b1d109c61dba25b7bc5368c604d3952ff1db250f66d52a7",
    "344a51cacea78fe6cb0b58c01213710e79f1513511c2fb9256afd41dcc475e2a",
)
CACHE_KEY = hashlib.sha256("/".join(TUNED_HASHES).encode()).hexdigest()[:20]
TUNED = BASE.parent / "S1ScanHelper" / ("macport-0.1.2-" + CACHE_KEY) / "wine"
EXTRAS = {
    "wineusb.so": ("e0413e7a2453604fe26a22f7f700e14b3f0ac0aab3d0b70f0115500cd941cfa8", TUNED_HASHES[1]),
    "ntdll.so": ("bedc9d0fd1182ed5cc302cef3fae4c943aa2f88602263d60faa7c5356c747d59", TUNED_HASHES[2]),
}


def check_digest(path, expected):
    if path.resolve() != path or not path.is_file() or hashlib.sha256(path.read_bytes()).hexdigest() != expected:
        raise RuntimeError(f"文件版本或路径与测试配置不符，已停止。{path.name}")


def _scan_processes():
    rows = sp.check_output(["/bin/ps", "-axww", "-o", "uid=,pid=,comm="], text=True)
    processes = {}
    for line in rows.splitlines():
        fields = line.split(None, 2)
        if len(fields) != 3 or fields[0] != str(os.geteuid()) or not fields[1].isdigit():
            continue
        command = fields[2].strip().replace("\\", "/")
        wine = command.endswith("/wineserver") and any(
            tag in command for tag in ("S1ScanHelper/", "Bambu Scan (macport).app/", "/s1-session-"))
        if wine or command.endswith(("/BambuScanLauncher", "/Bambu Scan.exe", "/bambuscan-engine")):
            processes[int(fields[1])] = command
    return processes


def busy():
    return bool(_scan_processes())


def stage_extras(runtime):
    """Only stage a complete pinned pair into a disposable, unlaunched copy."""
    if not os.path.lexists(TUNED.parent):
        return False
    # Check both inputs before replacing either. Any error aborts preparation.
    for name, (stock, tuned) in EXTRAS.items():
        relative = BRIDGE_PATH.with_name(name)
        check_digest(runtime / relative, stock)
        check_digest(TUNED / relative, tuned)
    for name, (_, tuned) in EXTRAS.items():
        relative = BRIDGE_PATH.with_name(name)
        target = runtime / relative
        target.unlink()
        shutil.copy2(TUNED / relative, target)
        check_digest(target, tuned)
        sp.run(["/usr/bin/codesign", "--verify", "--strict", target], check=True)
    return True


def chinese_paths():
    # Use the Mac's first preferred language, not Terminal's LC_ALL.
    try:
        languages = sp.check_output(["/usr/bin/defaults", "read", "-g", "AppleLanguages"],
                                    stderr=sp.DEVNULL, timeout=3)
        first = sp.check_output(["/usr/bin/plutil", "-extract", "0", "raw", "-o", "-", "-"],
                                input=languages, stderr=sp.DEVNULL, timeout=3).decode().strip()
    except (OSError, sp.SubprocessError, UnicodeError):
        return False
    parts = first.lower().replace("_", "-").split("-")
    return parts[0] == "zh" and (len(parts) == 1 or parts[1] in ("cn", "sg", "hans"))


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
        tuned = stage_extras(runtime)
    (session/"samples").mkdir(mode=0o700)
    print("计时副本已校验均衡版 USB 与内存组件。" if tuned else
          "未找到匹配的均衡版组件，计时副本沿用 macport 的 USB 与内存组件。")
    return app, tuned


def render(session, windows, launched, done):
    """Rebuild from the latest files, independently of any in-process preview."""
    _render(session, windows, launched, done, preview=False, allow_partial=True)


def _trace_files(session):
    paths = []
    counts = {}
    missing = False
    incomplete = False
    for path in sorted((session / "samples").glob("bridge-*.s1trace")):
        try:
            stat = path.lstat()
        except FileNotFoundError:
            missing = True
            continue
        size = stat.st_size
        counts[stat.st_dev, stat.st_ino] = size // RECORD.size
        if size < RECORD.size or size % RECORD.size:
            incomplete = True
        if size >= RECORD.size:
            paths.append(path)
    return paths, counts, incomplete, missing


def _render(session, windows, launched, done, *, preview, allow_partial):
    eligible = []
    for w in windows:
        key = w.start_ns, w.end_ns
        if (key in done or w.paused_ns is None or
                not launched <= w.start_ns <= w.end_ns <= w.paused_ns or
                (w.started_ns is not None and not launched <= w.started_ns <= w.start_ns)):
            continue
        if allow_partial or w.complete:
            eligible.append(w)
    if not eligible:
        return

    # A trace may rotate or shrink mid-read. Retry once with fresh paths and
    # counters so records from a discarded snapshot cannot be counted twice.
    expected = {}
    lost_trace = False
    for _ in range(2):
        paths, counts, incomplete, missing = _trace_files(session)
        # Renames preserve identity, but in-place truncation does too.
        # Keep the previous lower bound on complete records across retries.
        lost_trace |= missing or any(counts.get(key, -1) < count
                                    for key, count in expected.items())
        incomplete |= lost_trace
        if not paths or (incomplete and not allow_partial):
            return
        expected = counts
        timelines = [Timeline(w) for w in eligible]
        try:
            ingest_timelines(timelines, paths)
            break
        except FileNotFoundError:
            continue
        except ValueError as error:
            if str(error) not in ("Empty trace", "Trace changed during read"):
                raise
    else:
        return
    for data in timelines:
        w = data.window
        key = w.start_ns, w.end_ns
        if key in done:
            continue
        if (not data.sources or data.first is None or data.first < launched
                or data.first > w.end_ns or data.last < w.start_ns):
            continue
        data.pending |= incomplete
        covered = w.complete and data.covers_window and not (incomplete or data.truncated)
        if not covered and not allow_partial:
            continue
        if preview:
            kind, label = "preview", "暂停预览" if covered else "暂停预览（记录不完整）"
        elif covered and not data.pending:
            kind, label = "scan", "最终报告"
        else:
            kind, label = "partial", "记录不完整"
        # An incomplete snapshot must not block a later, complete one. Never
        # rewrite a preview or a user's edits when more data becomes available.
        if not covered or (data.pending and not preview):
            key += (w.complete, w.failures, w.peak_points, len(w.frame_ns), w.matched_markers,
                    w.zero_markers, w.observed_failures, data.last, data.seen)
        if key in done:
            continue
        folder = Path(tempfile.mkdtemp(prefix=f"{kind}-{len(done)+1:02d}-", dir=session))
        message = report(data)
        with (folder/"report.md").open("x", encoding="utf-8") as stream:
            stream.write(f"# S1 实测记录 · {label}\n\n{message}\n")
        data.export(folder/"frames.csv")
        html = timeline_html(data).replace("<title>", f"<title>{label} · ", 1)
        with (folder/"timeline.html").open("x", encoding="utf-8") as stream:
            stream.write(html.replace("<h1>", f"<h1>{label} · ", 1))
        print(f"{label}\n{message}\n报告目录", folder, flush=True)
        done.add(key)


class Stops:
    """Watch only new bytes for UI transitions. Parse the plugin logs after a stop."""
    def __init__(self, path):
        self.path, self.offset, self.key, self.tail = path, 0, None, b""
        self.anchor = b""

    def changed(self):
        try:
            if self.path.resolve() != self.path:
                self.key = None
                return False
            with self.path.open("rb") as f:
                st = os.fstat(f.fileno())
                key = st.st_dev, st.st_ino
                # copytruncate can truncate and regrow beyond the previous
                # offset between polls, retaining the original inode.
                f.seek(self.offset - len(self.anchor))
                if (self.key != key or st.st_size < self.offset or
                        f.read(len(self.anchor)) != self.anchor):
                    self.key, self.offset, self.tail, self.anchor = key, 0, b"", b""
                start = max(self.offset, st.st_size - (4 << 20))
                if start > self.offset:
                    self.tail = self.anchor = b""
                f.seek(start)
                block = f.read(st.st_size - start)
                self.offset = f.tell()
                self.anchor = (self.anchor + block[-128:])[-128:]
        except (OSError, RuntimeError):
            self.key = None
            return False
        chunk = self.tail + block
        head, _, tail = chunk.rpartition(b"\n")
        self.tail = tail[-128:]
        return bool(re.search(rb"Scan status changed from 7 to (?!7\b)[0-9]{1,3}[ \t\r]*$", head, re.M))


def watch(session, launched):
    previews = set()
    stops = Stops(BASE/"Logs/wine.log")
    running = loaded = False
    launcher = None
    replaced = False
    windows = []
    last_exit = None
    retry = 0
    while True:
        processes = _scan_processes()
        launchers = {pid for pid, name in processes.items() if name.endswith("/BambuScanLauncher")}
        # A restart can occur entirely between polls, even with a Wine helper
        # still running. Never adopt a different launcher or reopen the shared
        # logs after a new process appears during the old session's exit grace.
        if (launcher is not None and launchers and launcher not in launchers) or (
                last_exit is not None and processes):
            replaced = True
            break
        if not loaded and any((session/"samples").glob("bridge-*.s1trace")):
            loaded = True
            print("临时计时库已加载。设备在线后请手持扫描，暂停后等待报告。", flush=True)
        if processes:
            if launcher is None and launchers:
                launcher = min(launchers)
            running = True
        elif running:
            if last_exit is None:
                last_exit = time.monotonic()
                if loaded:
                    windows = read_windows(BASE) or windows
            elif time.monotonic() - last_exit > 5:
                break
            time.sleep(1)
            continue
        elif time.time_ns() > launched + 90_000_000_000:
            raise RuntimeError("启动超时。请检查 macport 窗口，工具没有关闭任何进程。")
        if stops.changed():
            retry = 3
            ready = time.monotonic() + 1.5
        if loaded and retry and time.monotonic() >= ready:
            windows = read_windows(BASE)
            _render(session, windows, launched, previews, preview=True, allow_partial=retry == 1)
            retry -= 1
            ready = time.monotonic() + 2
        time.sleep(1)
    # The bridge flushes its final buffered records on unload. Re-read even
    # scans that had full frame coverage in an earlier, still-open trace.
    done = set()
    if loaded:
        render(session, windows if replaced else read_windows(BASE), launched, done)
    if not done:
        if previews:
            print("退出时无法重新核对记录，已保留暂停预览。")
        else:
            print("未找到同一时段的暂停扫描和计时数据。没有用旧记录替代。")
    if not replaced and not busy():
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
        app, tuned = prepare(session)
        if args.prepare:
            print("独立副本、校验值、签名、GPU 计算和计数对照均通过。未启动 Bambu Scan。")
            return
        if busy():
            raise RuntimeError("Bambu Scan 已启动，未开启第二个实例。")
        print("本次直接启动 Bambu Scan，无需在 S1 扫描助手中再次启动。", flush=True)
        print("本次记录保存在", session, flush=True)
        chinese = chinese_paths()
        extra = []
        if tuned:
            extra += ["--env", "S1_PHYSICAL_BUDGET=1"]
        if chinese:
            extra += ["--env", "LC_ALL=", "--env", "LC_CTYPE=zh_CN.UTF-8"]
        print("优先保留默认项目名，避免表情和生僻字。" if chinese else "建议使用英文和数字命名项目。")
        (session/"configuration.txt").write_text(
            f"tuned_usb_memory={int(tuned)}\nchinese_paths={int(chinese)}\n", encoding="ascii")
        launched = time.time_ns()
        (session/"started").write_text(str(launched))
        opened = True
        sp.run(["/usr/bin/open", "--env", "BAMBUSCAN_ASSUME_RAM_GB=16",
                "--env", f"BAMBUSCAN_WINE_ROOT={session/'wine'}",
                "--env", f"S1_BRIDGE_TRACE_DIR={session/'samples'}", *extra, app], check=True)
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
