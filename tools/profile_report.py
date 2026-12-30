# Adapted from bambu-scan-macport 45c2818 (MIT, see bridge/LICENSE).
"""Read numeric bridge samples and align them to local laser log timestamps."""
from array import array
from bisect import bisect_right
from collections import Counter
import csv
from dataclasses import dataclass, fields
from itertools import accumulate
import math
import os
from pathlib import Path
import stat
from statistics import median
import struct

RECORD = struct.Struct("<QQQII")
START, LAUNCH, DEVICE_COPY, COPY, ROWS, NARROW, LOCK, BATCH_WAIT, FULL, END = range(100, 110)
STREAM, DEVICE, EVENT, ELAPSED, QUERY, BATCH = 32, 33, 43, 44, 45, 50
WAITS = (STREAM, DEVICE, EVENT, BATCH_WAIT)
LIMIT = 128 << 20
MS = 1_000_000


def records(path, *, allow_full=False):
    """Take a size-bounded snapshot. Live files can have a partial final record."""
    if path != path.resolve():
        raise ValueError("Trace path contains a link")
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as f:
        meta = os.fstat(fd)
        if (not stat.S_ISREG(meta.st_mode) or meta.st_uid != os.geteuid() or
                meta.st_mode & 0o077 or meta.st_size > LIMIT):
            raise ValueError("Expected a private trace from this user")
        left = meta.st_size // RECORD.size * RECORD.size
        previous = 0
        if left < RECORD.size:
            raise ValueError("Empty trace")
        while left:
            n = min(left, RECORD.size * 8192)
            block = f.read(n)
            if len(block) != n:
                raise ValueError("Trace changed during read")
            left -= n
            for row in RECORD.iter_unpack(block):
                end, duration, units, kind, error = row
                if not previous and (kind, units) != (START, 1):
                    raise ValueError("Missing trace header or unsupported version")
                if end <= 0 or end < previous or duration > end:
                    raise ValueError("Invalid timing or system clock change")
                if kind == FULL and not allow_full:
                    raise ValueError("128 MiB trace limit reached. Use a shorter session.")
                previous = end
                yield row


def verify_control(folder, samples):
    files = list(folder.glob("*.s1trace"))
    if len(files) != 1:
        raise RuntimeError("Expected one profile for this run")
    counts = Counter()
    ops = 0
    for _, duration, units, kind, status in records(files[0]):
        counts[kind] += 1
        if status or (kind in WAITS and not duration):
            raise RuntimeError("Invalid engine result or timer")
        if kind in (BATCH_WAIT, BATCH):
            ops += units
    reps = samples + 4
    expected = {START: 1, END: 1, LAUNCH: 88*reps, COPY: 42, ROWS: 18*reps,
                NARROW: 16*reps, BATCH_WAIT: 41*reps, BATCH: 5*reps,
                STREAM: 50*reps, EVENT: 5*reps}
    if ops != 88*reps or any(counts[k] != value for k, value in expected.items()):
        raise RuntimeError(f"Trace counts failed: {counts}, {ops} ops")
    print(f"Verified {ops} kernel launches, {counts[ROWS]+counts[NARROW]} 2D copies, "
          f"{counts[NARROW]} eligible. Trace size {files[0].stat().st_size} bytes.")
    files[0].unlink()


@dataclass
class Bucket:
    offset_ns: int = 0
    frame_count: int = 0
    window_ns: int = 0
    failed_frames: int = -1
    failed_without_markers: int = -1
    launches: int = 0
    batches: int = 0
    batch_ops: int = 0
    wait_batches: int = 0
    stream_syncs: int = 0
    device_syncs: int = 0
    event_syncs: int = 0
    cpu_copies: int = 0
    cpu_bytes: int = 0
    queued_copies: int = 0
    queued_bytes: int = 0
    rows_calls: int = 0
    narrow_calls: int = 0
    narrow_bytes: int = 0
    wait_ns: int = 0
    batch_wait_ns: int = 0
    stream_wait_ns: int = 0
    device_wait_ns: int = 0
    event_wait_ns: int = 0
    async_submit_ns: int = 0
    other_ipc_ns: int = 0
    cpu_copy_ns: int = 0
    narrow_ns: int = 0
    lock_ge_1us_ns: int = 0
    nonzero_status: int = 0

    def count(self, kind, units, status):
        self.nonzero_status += bool(status)
        if kind == LAUNCH:
            self.launches += 1
        elif kind in (BATCH, BATCH_WAIT):
            self.batches += 1
            self.batch_ops += units
            self.wait_batches += kind == BATCH_WAIT
        elif kind == STREAM:
            self.stream_syncs += 1
        elif kind == DEVICE:
            self.device_syncs += 1
        elif kind == EVENT:
            self.event_syncs += 1
        elif kind == DEVICE_COPY:
            self.queued_copies += 1
            self.queued_bytes += units
        elif kind in (COPY, ROWS, NARROW):
            self.cpu_copies += 1
            self.cpu_bytes += units
            self.rows_calls += kind in (ROWS, NARROW)
            if kind == NARROW:
                self.narrow_calls += 1
                self.narrow_bytes += units

    def add_duration(self, kind, ns):
        if kind in WAITS:
            self.wait_ns += ns
            if kind == BATCH_WAIT:
                self.batch_wait_ns += ns
            elif kind == STREAM:
                self.stream_wait_ns += ns
            elif kind == DEVICE:
                self.device_wait_ns += ns
            else:
                self.event_wait_ns += ns
        elif kind == BATCH:
            self.async_submit_ns += ns
        elif kind == LOCK:
            self.lock_ge_1us_ns += ns
        elif kind in (COPY, ROWS, NARROW):
            self.cpu_copy_ns += ns
            if kind == NARROW:
                self.narrow_ns += ns
        elif kind < START:
            self.other_ipc_ns += ns


LOCK_ORIGINS = ("未分类（旧计时版）", "初始化", "内核提交", "数据拷贝", "流同步",
                "设备同步", "分配或释放", "显存查询", "内存填充", "事件操作", "其他入口")


class Intervals:
    """Merge by nondecreasing completion, including nested and overlapping waits."""
    def __init__(self):
        self.edges = array("Q")

    def add(self, start, end):
        if start >= end:
            return
        while self.edges and start <= self.edges[-1]:
            self.edges.pop()
            start = min(start, self.edges.pop())
        self.edges.extend((start, end))

    def duration(self):
        return sum(self.edges[i+1] - self.edges[i] for i in range(0, len(self.edges), 2))

    def intersection(self, other):
        a, b = self.edges, other.edges
        i = j = ns = 0
        while i < len(a) and j < len(b):
            ns += max(0, min(a[i+1], b[j+1]) - max(a[i], b[j]))
            if a[i+1] <= b[j+1]:
                i += 2
            else:
                j += 2
        return ns


class Timeline:
    """Bin by nearest *observed* timestamp, never invent a frame identity."""
    def __init__(self, window):
        counts = Counter(window.frame_ns)
        times = sorted(counts)
        if not times:
            raise ValueError("No laser frames")
        self.window = window
        gaps = [b-a for a, b in zip(times, times[1:])]
        # Half an observed interval at either edge, bounded by actual UI transitions.
        half = max(1, int(median(gaps) / 2)) if gaps else MS // 2
        left, right = times[0] - half, times[-1] + half
        if window.started_ns is not None:
            left = max(left, min(times[0], window.started_ns))
        if window.paused_ns is not None:
            right = min(right, max(times[-1]+1, window.paused_ns))
        self.edges = [left] + [(a+b+1)//2 for a, b in zip(times, times[1:])] + [right]
        self.bins = [Bucket(t-times[0], counts[t], self.edges[i+1]-self.edges[i])
                     for i, t in enumerate(times)]
        if len(window.failed_frames) == window.failures:
            missed = Counter(t for t, _ in window.failed_frames)
            zero = Counter(t for t, number in window.failed_frames if number == 0)
            for t, b in zip(times, self.bins):
                b.failed_frames = missed[t]
                b.failed_without_markers = zero[t]
        self.gaps = gaps
        self.seen = 0
        self.first = self.last = None
        self.pending = False
        self.truncated = False
        self.sources = 0
        self.covers_window = False
        self.calls = {kind: array("Q") for kind in (*WAITS, LOCK)}
        self.lock_ns = self.overlap_ns = 0
        self.origin_ns = Counter()

    def add(self, row):
        end, _, _, kind, _ = row
        if kind == START:
            self.first = min(self.first or end, end)
        self.last = max(self.last or end, end)
        if kind not in (START, END):
            self._add_call(row)

    def _add_call(self, row, locks=None, sync=None):
        end, duration, units, kind, status = row
        left, right = self.edges[0], self.edges[-1]
        if end < left or end-duration >= right:
            return
        self.seen += 1
        # Attribute one count to the completion. Divide time, never counts,
        # for operations spanning several frame windows.
        if left <= end < right:
            self.bins[bisect_right(self.edges, end)-1].count(kind, units, status)
            # Percentiles describe whole calls, never a piece split over bins.
            if kind in self.calls and end - duration >= left:
                self.calls[kind].append(duration)
        start, stop = max(left, end-duration), min(end, right)
        if start < stop:
            if kind == LOCK and locks is not None:
                locks.add(start, stop)
                origin = LOCK_ORIGINS[min(units, len(LOCK_ORIGINS)-1)]
                self.origin_ns[origin] += stop-start
            elif kind in WAITS and sync is not None:
                sync.add(start, stop)
            i = bisect_right(self.edges, start)-1
            while start < stop:
                boundary = min(stop, self.edges[i+1])
                self.bins[i].add_duration(kind, boundary-start)
                i += 1
                start = boundary

    def ingest(self, paths):
        ingest_timelines([self], paths)

    def total(self, field):
        return sum(getattr(b, field) for b in self.bins)

    def export(self, path):
        # Only numeric offsets relative to the first frame. Do not export epoch time.
        with path.open("x", newline="") as f:
            writer = csv.writer(f, lineterminator="\n")
            names = [entry.name for entry in fields(Bucket)]
            writer.writerow(names)
            for b in self.bins:
                writer.writerow([getattr(b, key) for key in names])


def ingest_timelines(timelines, paths):
    """Stream each process once, routing calls by the full span of each timeline."""
    ordered = sorted(timelines, key=lambda data: data.edges[0])
    if not ordered:
        return
    lefts = [data.edges[0] for data in ordered]
    # Right edges need not be sorted when one scan contains another.
    rights = list(accumulate((data.edges[-1] for data in ordered), max))
    for path in paths:
        targets = [(data, Intervals(), Intervals()) for data in ordered]
        rows = records(path, allow_full=True)
        last = next(rows)  # records validates the mandatory START header.
        begin = last[0]
        truncated = False
        for row in rows:
            end, duration, _, kind, _ = row
            if kind == FULL:
                truncated = True
                break
            last = row
            if kind in (START, END):
                continue
            if len(targets) == 1:
                data, locks, sync = targets[0]
                data._add_call(row, locks, sync)
                continue
            # Count completions at the left edge, exclude starts at the right.
            # Later completions can still span earlier windows.
            stop = bisect_right(lefts, end)
            start = bisect_right(rights, end-duration, 0, stop)
            for i in range(start, stop):
                data, locks, sync = targets[i]
                data._add_call(row, locks, sync)

        # A splash process and a later scan cannot jointly cover a window.
        # Compare lock and sync intervals only within their own process.
        for data, locks, sync in targets:
            data.first = min(data.first or begin, begin)
            data.last = max(data.last or last[0], last[0])
            if truncated:
                data.truncated = data.pending = True
            data.lock_ns += locks.duration()
            data.overlap_ns += locks.intersection(sync)
            if begin > data.edges[-1] or last[0] < data.edges[0]:
                continue
            data.sources += 1
            if last[3] != END:
                data.pending = True
            if begin <= data.window.start_ns and last[0] >= data.window.end_ns:
                data.covers_window = True


def p95(values):
    return sorted(values)[math.ceil(len(values)*.95)-1] if values else 0


def clusters(window):
    """Group confirmed failed frame IDs by time proximity, not causation."""
    result = []
    for t, markers in sorted(window.failed_frames):
        offset = t-window.start_ns
        if not result or offset-result[-1][1] > 100*MS:
            result.append([offset, offset, 0, 0])
        group = result[-1]
        group[1] = offset
        group[2] += 1
        group[3] += markers == 0
    return sorted(result, key=lambda row: -row[2])


def marker_coverage(w):
    if w.matched_markers < 0:
        return ""
    n = len(w.frame_ns)
    text = f"{w.matched_markers:,}/{n:,} 帧有唯一的标记记录，其中 {w.zero_markers:,} 帧未识别到标记点。"
    if w.matched_markers < n:
        text += f"其余 {n-w.matched_markers:,} 帧缺少记录或有重复，无法确定匹配结果。"
    return text


def report(data, with_trace=True):
    w = data.window
    n = len(w.frame_ns)
    seconds = (w.end_ns - w.start_ns) / 1e9
    rate = f"{(n-1)/seconds:.2f}" if seconds > 0 and n > 1 else "—"
    def value(v):
        return f"{v:,}" if v >= 0 else "未知"
    lines = [
        f"激光输入 {n:,} 帧，首末间隔 {seconds:.3f} 秒，平均 {rate} 帧/秒。",
        f"标记点峰值 {value(w.peak_markers)}，匹配失败事件数 {value(w.failures)}，点数峰值 {value(w.peak_points)}。",
        f"共 {len(data.bins):,} 个不同时间戳，去重后相邻间隔 P95 为 {p95(data.gaps)/MS:.2f} 毫秒。",
    ]
    if w.matched_markers >= 0:
        lines.append(marker_coverage(w))
    if not w.complete:
        if w.paused_ns is None:
            lines.append("尚未检测到暂停或结束。")
        else:
            lines.append("已暂停或结束，部分扫描日志无法完整核对。")
        if w.failures < 0 and w.observed_failures >= 0:
            lines.append(f"在可读日志中观察到 {w.observed_failures:,} 条标记匹配失败消息，无法据此推算全段成功率。")
    if w.failure_codes:
        lines.append("本段失败事件按错误码分组。 " + "，".join(
            f"{code} 共 {count} 次" for code, count in sorted(w.failure_codes.items())) + "。")
    if w.failed_frames:
        zero = sum(v == 0 for _, v in w.failed_frames)
        lines.append(f"按帧号核对 {len(w.failed_frames)} 个失败帧，{zero} 帧的标记点数为零。")
        for start, end, count, without in clusters(w)[:4]:
            lines.append(f"- 第 {start/1e9:.2f} 至 {end/1e9:.2f} 秒有 {count} 个失败帧，其中 {without} 帧没有标记点。")
        lines.append("相邻失败间隔不超过 100 毫秒时归为一组，最多展示失败帧数最多的四组。")
    if not with_trace:
        lines.append("本段仅有扫描日志，无法还原桥接调用。")
        return "\n".join(lines)
    if data.sources > 1:
        lines.append(f"同一时段有 {data.sources} 份进程记录，耗时已汇总，可能重叠。")
    if data.truncated:
        lines.append("计时文件已达到容量上限，仅保留了写满前的记录。")
    if not data.covers_window:
        lines.append("计时记录没有覆盖整个扫描区间，以下仅为重叠部分。")
    if data.pending and not data.truncated:
        lines.append("计时尚未收到结束标记，尾部可能仍在缓冲。")
    if not data.seen:
        return "\n".join(lines + ["没有观察到同一时段的桥接调用，无法判断计算负载。"])
    total = data.total
    lines.extend([
        f"计算入队 {total('launches'):,} 次，提交 {total('batches'):,} 批，"
        f"其中 {total('wait_batches'):,} 批要求等待。",
        f"独立同步请求包括流 {total('stream_syncs'):,} 次、设备 {total('device_syncs'):,} 次、"
        f"事件 {total('event_syncs'):,} 次。",
        f"CPU 拷贝 {total('cpu_copies'):,} 次，共 {total('cpu_bytes')/(1<<20):.2f} MiB。"
        f"其中二维拷贝 {total('rows_calls'):,} 次，符合窄行合并条件 {total('narrow_calls'):,} 次。",
        f"设备间拷贝入队 {total('queued_copies'):,} 次，共 {total('queued_bytes')/(1<<20):.2f} MiB。",
        "",
        "| 主机侧测量项 | 累计毫秒 | 每输入帧平均毫秒 | 按时间窗口的 P95 毫秒 |",
        "| --- | ---: | ---: | ---: |",
    ])
    for key, label in (("wait_ns", "同步往返合计"), ("device_wait_ns", "其中设备同步"),
                       ("batch_wait_ns", "其中同步提交批次"), ("stream_wait_ns", "其中流同步"),
                       ("event_wait_ns", "其中事件同步"), ("async_submit_ns", "异步批次提交往返"),
                       ("other_ipc_ns", "其他进程间请求"), ("cpu_copy_ns", "CPU 拷贝"),
                       ("narrow_ns", "其中符合窄行条件"), ("lock_ge_1us_ns", "获取锁耗时 ≥ 1 微秒")):
        values = [getattr(b, key)/MS for b in data.bins]
        lines.append(f"| {label} | {sum(values):.3f} | {sum(values)/n:.4f} | {p95(values):.4f} |")
    if any(data.calls.values()):
        lines.extend(["", "下表只统计起止都落在测量窗口内的完整调用。长调用可能横跨多帧。",
                      "", "| 单次调用 | 次数 | P95 毫秒 | 最长毫秒 |",
                      "| --- | ---: | ---: | ---: |"])
        for kind, name in ((DEVICE, "设备同步"), (BATCH_WAIT, "同步提交批次"),
                           (STREAM, "流同步"), (EVENT, "事件同步"), (LOCK, "获取锁 ≥ 1 微秒")):
            values = data.calls[kind]
            if values:
                lines.append(f"| {name} | {len(values):,} | {p95(values)/MS:.3f} | {max(values)/MS:.3f} |")
    lines += ["", "按激光帧时间就近关联，同一时间戳的多帧共享窗口。计算可能跨帧排队。"
              "同步往返包括调度和通信，不能据此计算 GPU 执行时间。多个线程的锁等待可重叠，请勿将各行相加。"]
    if data.lock_ns:
        lines += ["", f"同一进程内合并重叠的锁等待后共 {data.lock_ns/1e9:.3f} 秒。"
                  f"其中 {data.overlap_ns/1e9:.3f} 秒与同步往返重叠，占 {100*data.overlap_ns/data.lock_ns:.2f}%。"
                  "重叠无法证明因果，也不能直接当作可节省的时间。"]
        if any(name != LOCK_ORIGINS[0] for name in data.origin_ns):
            lines.append("按等待方的入口累计，包含线程之间的重叠。")
            lines.extend(f"- {name}　{ns/MS:.3f} 毫秒" for name, ns in data.origin_ns.most_common())
    if total("nonzero_status"):
        lines.append(f"共 {total('nonzero_status')} 次非零返回，含事件尚未就绪等状态。")
    return "\n".join(lines)

def timeline_html(data):
    """Portable chart. Only relative times and aggregate numbers are included."""
    from html import escape
    w = data.window
    n = len(w.frame_ns)
    elapsed = (w.end_ns-w.start_ns)/1e9
    rate = f"{(n-1)/elapsed:.2f}" if elapsed > 0 else "—"
    aligned = len(w.failed_frames) == w.failures
    step = max(1, math.ceil((elapsed+0.001)/60))
    totals, misses, zeros = Counter(), Counter(), Counter()
    device, batch = Counter(), Counter()
    for b in data.bins:
        pos = b.offset_ns // (step*1_000_000_000)
        totals[pos] += b.frame_count
        device[pos] += b.device_wait_ns
        batch[pos] += b.batch_wait_ns
        if aligned:
            misses[pos] += b.failed_frames
            zeros[pos] += b.failed_without_markers
    ceiling = max(totals.values())
    bars = []
    for i in range(max(totals)+1):
        label = f"第 {step*i} 至 {min(elapsed,step*(i+1)):g} 秒 · 输入 {totals[i]} 帧"
        if aligned:
            label += f" · 匹配失败 {misses[i]} 帧 · 其中无标记点 {zeros[i]} 帧"
        if data.seen:
            label += f" · 设备同步 {device[i]/MS:.1f} ms · 同步提交批次 {batch[i]/MS:.1f} ms"
        h = 100*totals[i]/ceiling
        err = 100*misses[i]/ceiling
        tick = str(i*step) if i % max(1, math.ceil(len(totals)/9)) == 0 else ""
        bars.append(f'<button aria-label="{label}"><span style="height:{h:.4f}%"></span>'
                    f'<b style="height:{err:.4f}%"></b><small>{tick}</small></button>')
    groups = "".join(f"<tr><td>{a/1e9:.2f} – {b/1e9:.2f} 秒</td><td>{count}</td>"
                     f"<td>{zero}</td></tr>" for a, b, count, zero in clusters(w)[:6])
    rows = (f'<h2>匹配失败最集中的时段</h2><table><thead><tr><th>距首帧时间</th>'
            f'<th>失败帧数</th><th>其中无标记点</th></tr></thead><tbody>{groups}</tbody></table>'
            '<p>相邻失败帧相隔不超过 100 毫秒时归为一组。按失败帧数排序，最多展示六组。</p>'
            if groups else "")
    if aligned and sum(zeros.values()) > w.failures/2:
        advice = (f"共 {w.failures} 个匹配失败帧，其中 {sum(zeros.values())} 帧没有识别到标记点。"
                  "下次在转角前减速，让新旧视角里的多个标记点同时入镜。")
    elif not aligned:
        advice = (marker_coverage(w) or "无法按帧号完整核对匹配结果。") + "柱形仅展示激光输入。"
    else:
        advice = f"已按帧号核对 {w.failures} 个匹配失败帧。"
    peak = f"{w.peak_points:,}" if w.peak_points >= 0 else "—"
    heading = "已暂停或结束" if w.paused_ns is not None else "未检测到暂停"
    legend = "绿色和橙色合计为输入帧数，橙色标出匹配失败帧。" if aligned else "绿色表示输入帧数。"
    if data.seen:
        legend += "选中柱子可查看该段累计的主机同步等待时间。"
    explanation = escape(report(data, with_trace=bool(data.first)))
    return """<!doctype html><html lang="zh-CN"><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'">
<title>S1 扫描时间线</title><style>
*{box-sizing:border-box}body{background:#f0f5f5;color:#142f35;font:16px/1.65 -apple-system,sans-serif;margin:0}
main{max-width:940px;margin:auto;padding:5vw 4vw}header{font-weight:650;color:#087e73}
h1{font-size:clamp(26px,4vw,40px);margin:8px 0}h2{font-size:19px}article,section{background:white;border-radius:16px;padding:22px;margin:18px 0}
section{display:grid;grid-template-columns:repeat(4,1fr);gap:18px}section strong{font-size:clamp(21px,3vw,30px);display:block}
p,small,section,th{color:#47636a}section strong,output{color:#143e43}.chart{display:flex;gap:3px;height:166px;margin:32px 0;border-bottom:1px solid #94acae}
button{flex:1;min-width:0;position:relative;border:0;padding:0;cursor:crosshair;background:#f3f7f7}
button:hover,button:focus{background:#cfebea;outline:2px solid #1e4449}span,b{width:100%;position:absolute;bottom:0;left:0;background:#17998e;border-radius:3px 3px 0 0}
b{background:#db552f}small{position:absolute;top:100%;left:0}table{width:100%;text-align:right;border-collapse:collapse}
td,th{border-bottom:1px solid #e3ecec;padding:8px 0;font-variant-numeric:tabular-nums}td:first-child,th:first-child{text-align:left}
output{font-size:14px}details{margin-top:24px}pre{white-space:pre-wrap;overflow-wrap:anywhere;font:14px/1.7 -apple-system,sans-serif}
@media(max-width:620px){section{grid-template-columns:1fr 1fr}.chart{gap:1px}article{padding:16px}td,th{font-size:13px}}
</style>""" + f"""<main><header>Bambu Lab S1　/　{heading}</header><h1>扫描时间线</h1>
<section><div>持续时间（秒）<strong>{elapsed:.3f}</strong></div><div>激光输入帧<strong>{n:,}</strong></div>
<div>输入帧率<strong>{rate}</strong></div><div>点数峰值<strong>{peak}</strong></div></section>
<article><h2>激光输入与匹配结果</h2>{advice}
<p>每柱 {step} 秒，末柱按实际时长统计。{legend}</p>
<div class="chart">{''.join(bars)}</div><output>移动指针、点按或用 Tab 选中柱子查看帧数。</output></article>
<article>{rows}<details><summary>查看测量数据和统计范围</summary><pre>{explanation}</pre></details>
<p>时间从首个激光输入帧起算。帧率反映重建输入，无法单独判断模型精度或 GPU 性能。</p></article></main>""" + """
<script>for(const el of document.querySelectorAll('button')){
const show=()=>document.querySelector('output').textContent=el.getAttribute('aria-label');
for(const name of ['pointerenter','click','focus'])el.addEventListener(name,show);
}</script></html>"""
