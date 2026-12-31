# Adapted from bambu-scan-macport 45c2818 (MIT, see bridge/LICENSE).
"""Offline tests for the one-session diagnostic tool. No hardware or app access."""
import contextlib
import hashlib
import io
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]/"tools"))
import live_profile as lp
import profile_report as pr
from scan_windows import Window

T = 1_866_111_222_000_000_000
MS = pr.MS
LAUNCHED = T - 1000*MS
PAUSE = b"Scan status changed from 7 to 8\r\n"


def window():
    frames = [T, T+10*MS, T+10*MS, T+20*MS]
    return Window(T, frames[-1], frames, True, 2, 304, 8, T-3*MS, T+150*MS,
                  {-3: 1, -21: 1}, [(T, 0), (T+10*MS, 1)])


def sample(offset, ns, units, kind, error=0):
    return (T+offset*MS, ns, units, kind, error)


def span(left, right):
    first, last = T+left*MS, T+(right-1)*MS
    return Window(first, last, [first, last], True, 0, 0, 0, first, T+right*MS)


class LiveTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        folder = self.root/"samples"
        folder.mkdir()
        self.trace = folder/"bridge-1-test.s1trace"
        self.write_trace(sample(-120, 0, 1, pr.START), sample(5, 0, 1, pr.LAUNCH),
                         sample(20, 20*MS, 4, pr.BATCH_WAIT), sample(22, MS, 96, pr.NARROW),
                         sample(300, 0, 0, pr.END))

    def write_trace(self, *rows):
        self.trace.write_bytes(b"".join(pr.RECORD.pack(*row) for row in rows))
        self.trace.chmod(0o600)

    def test_overlap_and_equal_timestamps(self):
        data = pr.Timeline(window())
        data.ingest([self.trace])
        self.assertEqual([b.frame_count for b in data.bins], [1, 2, 1])
        self.assertEqual([b.wait_ns for b in data.bins], [5*MS, 10*MS, 5*MS])
        self.assertEqual([b.launches for b in data.bins], [0, 1, 0])
        self.assertEqual(data.total("wait_batches"), 1)
        self.assertEqual(data.total("batch_ops"), 4)
        self.assertEqual(data.total("narrow_calls"), 1)
        self.assertEqual(data.total("cpu_bytes"), 96)
        self.assertEqual(data.total("failed_frames"), 2)
        self.assertFalse(data.pending)

    def test_charge_only_intersection(self):
        data = pr.Timeline(window())
        data.add(sample(31, 50*MS, 1, pr.DEVICE))
        self.assertEqual(data.total("device_wait_ns"), 28*MS)
        self.assertEqual(data.total("device_syncs"), 0)
        data.add(sample(-14, MS, 9, pr.BATCH_WAIT))
        data.add(sample(5, MS, 0, pr.LOCK))
        data.add(sample(12, MS, 0, pr.ELAPSED))
        self.assertEqual(data.total("wait_ns"), 28*MS)
        self.assertEqual(data.total("lock_ge_1us_ns"), MS)
        self.assertEqual(data.total("other_ipc_ns"), MS)

    def test_nested_and_adjacent_windows_match_independent_ingestion(self):
        self.write_trace(sample(-10, 0, 1, pr.START),
                         sample(0, 0, 1, pr.LAUNCH),
                         sample(10, 10*MS, 1, pr.STREAM),
                         sample(10, 0, 1, pr.LAUNCH),
                         sample(15, 5*MS, 1, pr.DEVICE),
                         sample(20, 0, 1, pr.LAUNCH),
                         sample(35, 0, 1, pr.LAUNCH),
                         sample(45, 55*MS, 3, pr.LOCK),
                         sample(48, 0, 0, pr.FULL))
        other = self.trace.with_name("bridge-2-test.s1trace")
        other.write_bytes(b"".join(pr.RECORD.pack(*row) for row in (
            sample(12, 0, 1, pr.START), sample(19, 6*MS, 0, pr.EVENT),
            sample(25, 0, 0, pr.END))))
        other.chmod(0o600)
        paths = [self.trace, other]
        scans = [span(10, 20), span(-5, 40), span(0, 10), span(50, 60)]
        timelines = [pr.Timeline(w) for w in scans]
        pr.ingest_timelines(timelines, paths)
        second, outer, first, later = timelines
        self.assertEqual([data.total("launches") for data in timelines], [1, 4, 1, 0])
        self.assertEqual(first.total("stream_syncs"), 0)
        self.assertEqual(first.total("stream_wait_ns"), 10*MS)
        self.assertEqual(second.total("stream_syncs"), 1)
        self.assertEqual(second.total("stream_wait_ns"), 0)
        self.assertEqual(list(second.calls[pr.STREAM]), [])
        self.assertEqual(list(second.calls[pr.DEVICE]), [5*MS])
        self.assertEqual(second.lock_ns, 10*MS)
        self.assertEqual(second.overlap_ns, 5*MS)
        self.assertEqual(outer.overlap_ns, 15*MS)
        self.assertEqual([data.sources for data in timelines], [2, 2, 1, 0])
        self.assertTrue(later.truncated and later.pending)
        self.assertEqual(later.last, T+45*MS)
        for data in timelines:
            single = pr.Timeline(data.window)
            single.ingest(paths)
            self.assertEqual(vars(data), vars(single))
            self.assertEqual(pr.report(data), pr.report(single))
            self.assertEqual(pr.timeline_html(data), pr.timeline_html(single))

    def test_render_reads_each_trace_once_and_keeps_scan_order(self):
        other = self.trace.with_name("bridge-2-test.s1trace")
        other.write_bytes(self.trace.read_bytes() + b"partial")
        other.chmod(0o600)
        scans = [span(10, 20), span(0, 10)]
        done = set()
        with patch.object(pr, "records", wraps=pr.records) as read, \
                contextlib.redirect_stdout(io.StringIO()):
            lp.render(self.root, scans, LAUNCHED, done)
            self.assertEqual([call.args[0] for call in read.call_args_list], [self.trace, other])
            self.assertEqual(len(list(self.root.glob("partial-*"))), 2)
            other.write_bytes(self.trace.read_bytes())
            read.reset_mock()
            lp.render(self.root, scans + scans, LAUNCHED, done)
            self.assertEqual(read.call_count, 2)
            first, second = sorted(self.root.glob("scan-*/report.md"))
            self.assertIn("计算入队 0 次", first.read_text())
            self.assertIn("计算入队 2 次", second.read_text())
            read.reset_mock()
            lp.render(self.root, scans, LAUNCHED, done)
            read.assert_not_called()

    def test_call_percentiles_do_not_count_fragments(self):
        data = pr.Timeline(window())
        data.ingest([self.trace])
        data.add(sample(31, 50*MS, 0, pr.DEVICE))
        self.assertEqual(list(data.calls[pr.BATCH_WAIT]), [20*MS])
        self.assertEqual(len(data.calls[pr.DEVICE]), 0)
        text = pr.report(data)
        self.assertIn("| 同步提交批次 | 1 | 20.000 | 20.000 |", text)
        self.assertIn("| 其中设备同步 | 28.000 |", text)
        self.assertIn("同步提交批次 20.0 ms", pr.timeline_html(data))

    def test_paused_marker_gap_does_not_imply_tracking_success(self):
        w = window()
        w.complete, w.failures, w.failed_frames, w.failure_codes = False, -1, [], {}
        w.matched_markers, w.zero_markers, w.observed_failures = 3, 0, 0
        data = pr.Timeline(w)
        text = pr.report(data, False)
        self.assertIn("3/4 帧有唯一", text)
        self.assertIn("匹配失败事件数 未知", text)
        self.assertIn("0 条标记匹配失败消息", text)
        html = pr.timeline_html(data)
        self.assertIn("已暂停或结束", html)
        self.assertIn("其余 1 帧", html)
        self.assertNotIn("橙色标出", html)
        self.assertNotIn("设备同步", html)

    def test_lock_union_clips_and_never_matches_another_process(self):
        self.write_trace(sample(-80, 0, 1, pr.START),
                         sample(6, 10*MS, 3, pr.LOCK),
                         sample(7, 2*MS, 0, pr.STREAM),
                         sample(8, 5*MS, 0, pr.DEVICE),
                         sample(10, 1*MS, 4, pr.LOCK),
                         sample(12, 20*MS, 1, pr.LOCK),
                         sample(90, 80*MS, 0, pr.LOCK),
                         sample(92, 0, 0, pr.END))
        trace = self.trace.with_name("bridge-extra.s1trace")
        trace.write_bytes(b"".join(pr.RECORD.pack(*row) for row in (
            sample(-80, 0, 1, pr.START), sample(30, 40*MS, 1, pr.BATCH_WAIT),
            sample(50, 0, 0, pr.END))))
        trace.chmod(0o600)
        data = pr.Timeline(window())
        data.ingest([self.trace, trace])
        self.assertEqual(data.lock_ns, 28*MS)
        self.assertEqual(data.overlap_ns, 5*MS)
        self.assertEqual(data.origin_ns["初始化"], 15*MS)
        self.assertEqual(data.origin_ns["数据拷贝"], 9*MS)
        self.assertIn("17.86%", pr.report(data))
        self.assertEqual(sum(data.origin_ns.values()), data.total("lock_ge_1us_ns"))

    def test_cap_and_backwards_clock(self):
        for bad in [sample(-1, 0, 1, pr.LAUNCH), sample(2, MS, 1, pr.FULL)]:
            self.write_trace(sample(0, 0, 1, pr.START), bad)
            with self.assertRaises(ValueError):
                list(pr.records(self.trace))

    def test_partial_record_and_private_path(self):
        self.write_trace(sample(-1, 0, 1, pr.START))
        with self.trace.open("ab") as stream:
            stream.write(b"partial")
        self.assertEqual(len(list(pr.records(self.trace))), 1)
        linked = self.root/"alias"
        linked.symlink_to(self.trace)
        with self.assertRaises(ValueError):
            list(pr.records(linked))
        self.trace.chmod(0o644)
        with self.assertRaises(ValueError):
            list(pr.records(self.trace))

    def test_report_rejects_old_scan_and_repeated_pause(self):
        done = set()
        with contextlib.redirect_stdout(io.StringIO()):
            lp.render(self.root, [window()], T+1, done)
            self.assertEqual(done, set())
            for _ in range(2):
                lp.render(self.root, [window()], LAUNCHED, done)
        folders = list(self.root.glob("scan-*"))
        self.assertEqual(len(folders), 1)
        for name in ("report.md", "timeline.html", "frames.csv"):
            text = (folders[0]/name).read_text()
            self.assertNotIn(str(T), text)
            self.assertNotIn(str(self.root), text)
        self.assertIn("按帧号", (folders[0]/"report.md").read_text())
        self.assertIn("输入 4 帧", (folders[0]/"timeline.html").read_text())

    def test_refuse_stale_or_disjoint_records(self):
        done = set()
        stale, running, backwards = window(), window(), window()
        stale.started_ns = LAUNCHED - MS
        running.paused_ns = None
        backwards.paused_ns = T
        lp.render(self.root, [stale, running, backwards], LAUNCHED, done)
        lp.render(self.root, [window()], T-80*MS, done)  # trace predates launch
        self.write_trace(sample(-90, 0, 1, pr.START), sample(-40, 0, 0, pr.END))
        lp.render(self.root, [window()], LAUNCHED, done)
        another = self.trace.with_name("bridge-2-test.s1trace")
        another.write_bytes(b"".join(pr.RECORD.pack(*row) for row in (
            sample(40, 0, 1, pr.START), sample(70, 0, 0, pr.END))))
        another.chmod(0o600)
        lp.render(self.root, [window()], LAUNCHED, done)
        self.assertFalse(done)
        self.assertEqual([p.name for p in self.root.iterdir()], ["samples"])

    def test_partial_and_pending_trace_reprocessed_without_overwriting(self):
        done = set()
        complete = self.trace.read_bytes()
        with contextlib.redirect_stdout(io.StringIO()):
            for size in (0, 8, pr.RECORD.size, 2*pr.RECORD.size+5, 4*pr.RECORD.size):
                self.trace.write_bytes(complete[:size])
                lp.render(self.root, [window()], LAUNCHED, done)
                self.assertNotIn((T, T+20*MS), done)
                self.assertFalse(list(self.root.glob("scan-*")))
            partials = list(self.root.glob("partial-*"))
            self.assertEqual(len(partials), 2)
            marker = partials[0]/"report.md"
            self.assertIn("记录不完整", marker.read_text())
            marker.write_text("Edited by user")
            self.trace.write_bytes(complete)
            lp.render(self.root, [window()], LAUNCHED, done)
            lp.render(self.root, [window()], LAUNCHED, done)
        self.assertIn((T, T+20*MS), done)
        self.assertEqual(marker.read_text(), "Edited by user")
        final, = self.root.glob("scan-*")
        self.assertIn("最终报告", (final/"timeline.html").read_text())

    def test_render_retries_rotated_trace_with_fresh_counters(self):
        replacement = self.trace.with_name("bridge-2-test.s1trace")
        read = pr.records

        def rotate(path, **kwargs):
            if path == self.trace:
                rows = read(path, **kwargs)
                yield next(rows)
                yield next(rows)
                rows.close()
                path.rename(replacement)
                raise ValueError("Trace changed during read")
            yield from read(path, **kwargs)

        scans = [span(0, 10), span(10, 20)]
        done = set()
        with patch.object(pr, "records", side_effect=rotate) as reads, \
                patch.object(lp, "report", wraps=lp.report) as reports, \
                contextlib.redirect_stdout(io.StringIO()):
            lp.render(self.root, iter(scans), LAUNCHED, done)
        self.assertEqual([call.args[0] for call in reads.call_args_list], [self.trace, replacement])
        self.assertEqual([call.args[0].total("launches") for call in reports.call_args_list], [1, 0])
        self.assertEqual(done, {(w.start_ns, w.end_ns) for w in scans})
        self.assertEqual(len(list(self.root.glob("scan-*"))), 2)

    def test_render_marks_missing_trace_incomplete_after_retry(self):
        missing = self.trace.with_name("bridge-2-test.s1trace")
        missing.write_bytes(self.trace.read_bytes())
        missing.chmod(0o600)
        read = pr.records

        def delete_on_open(path, **kwargs):
            if path == missing:
                path.unlink()
            yield from read(path, **kwargs)

        done = set()
        with patch.object(pr, "records", side_effect=delete_on_open), \
                contextlib.redirect_stdout(io.StringIO()):
            lp.render(self.root, [window()], LAUNCHED, done)
        partial, = self.root.glob("partial-*")
        self.assertIn("记录不完整", (partial / "report.md").read_text())
        self.assertFalse(list(self.root.glob("scan-*")))
        self.assertNotIn((T, T+20*MS), done)

    def test_retry_header_only_after_in_place_truncation_is_partial(self):
        other = self.trace.with_name("bridge-2-test.s1trace")
        other.write_bytes(self.trace.read_bytes())
        other.chmod(0o600)
        original = other.stat()
        fstat = os.fstat
        truncated = False

        def shrink(fd):
            nonlocal truncated
            st = fstat(fd)
            if not truncated and os.path.samestat(st, original):
                truncated = True
                # Keep the same file identity and a valid START header. The
                # first size-bounded read is short, the second one succeeds.
                os.truncate(other, pr.RECORD.size)
            return st

        done = set()
        with patch.object(pr.os, "fstat", side_effect=shrink), contextlib.redirect_stdout(io.StringIO()):
            lp.render(self.root, [window()], LAUNCHED, done)
        self.assertTrue(truncated)
        self.assertFalse(list(self.root.glob("scan-*")))
        partial, = self.root.glob("partial-*")
        self.assertIn("记录不完整", (partial / "report.md").read_text())
        self.assertNotIn((T, T+20*MS), done)

    def test_retry_remembers_trace_lost_during_enumeration(self):
        missing = self.trace.with_name("bridge-2-test.s1trace")
        missing.write_bytes(self.trace.read_bytes())
        missing.chmod(0o600)
        replacement = self.trace.with_name("bridge-3-test.s1trace")
        original = Path.lstat

        def rotate(path, *args, **kwargs):
            if path == missing:
                missing.unlink()
                self.trace.rename(replacement)
            return original(path, *args, **kwargs)

        done = set()
        with patch.object(Path, "lstat", rotate), contextlib.redirect_stdout(io.StringIO()):
            lp.render(self.root, [window()], LAUNCHED, done)
        self.assertTrue(replacement.exists())
        self.assertFalse(list(self.root.glob("scan-*")))
        partial, = self.root.glob("partial-*")
        self.assertIn("记录不完整", (partial / "report.md").read_text())
        self.assertNotIn((T, T+20*MS), done)

    def test_recover_after_short_read_but_surface_permanent_errors(self):
        done = set()
        with patch.object(pr, "records", side_effect=ValueError("Trace changed during read")) as reads:
            lp.render(self.root, [window()], LAUNCHED, done)
        self.assertEqual(reads.call_count, 2)
        self.assertFalse(done)
        self.write_trace(sample(-90, 0, 1, pr.START), sample(-95, 0, 0, pr.LAUNCH))
        with self.assertRaisesRegex(ValueError, "clock"):
            lp.render(self.root, [window()], LAUNCHED, done)

    def test_only_partial_report_for_disconnected_or_capped_trace(self):
        self.write_trace(sample(-90, 0, 1, pr.START), sample(2, 0, 1, pr.LAUNCH),
                         sample(8, 0, 0, pr.END))
        another = self.trace.with_name("bridge-2-test.s1trace")
        another.write_bytes(b"".join(pr.RECORD.pack(*row) for row in (
            sample(10, 0, 1, pr.START), sample(70, 0, 0, pr.END))))
        another.chmod(0o600)
        split = pr.Timeline(window())
        split.ingest([self.trace, another])
        self.assertEqual(split.sources, 2)
        self.assertFalse(split.covers_window)
        with contextlib.redirect_stdout(io.StringIO()):
            lp.render(self.root, [window()], LAUNCHED, set())
            another.unlink()
            self.write_trace(sample(-90, 0, 1, pr.START), sample(2, 0, 1, pr.LAUNCH),
                             sample(25, 0, 1, pr.LAUNCH), sample(70, 0, 0, pr.FULL))
            capped = pr.Timeline(window())
            capped.ingest([self.trace])
            self.assertTrue(capped.covers_window)
            self.assertTrue(capped.pending and capped.truncated)
            lp.render(self.root, [window()], LAUNCHED, set())
        self.assertEqual(len(list(self.root.glob("partial-*"))), 2)
        self.assertFalse(list(self.root.glob("scan-*")))

    def test_unknown_is_not_zero(self):
        w = window()
        w.failed_frames = []
        data = pr.Timeline(w)
        self.assertEqual(data.bins[0].failed_frames, -1)
        self.assertIn("仅展示激光输入", pr.timeline_html(data))
        self.assertIn("无法还原", pr.report(data, False))

    def test_pause_split_and_rotation(self):
        p = self.root/"wine.log"
        stops = lp.Stops(p)
        p.write_bytes(b"Scan status changed from 7 to ")
        self.assertFalse(stops.changed())
        with p.open("ab") as f:
            f.write(b"8\r\n")
        self.assertTrue(stops.changed())
        self.assertFalse(stops.changed())
        p.unlink()
        p.write_bytes(b"Scan status changed from 7 to 7\n")
        self.assertFalse(stops.changed())
        p.write_bytes(b"Scan status changed from 7 to 8oops\nnew\n")
        self.assertFalse(stops.changed())
        # A transition out of scanning can indicate pause or end.
        p.write_bytes(b"Scan status changed from 7 to 0\nnew\n")
        self.assertTrue(stops.changed())

    def test_same_inode_truncate_regrow_and_no_spliced_tail(self):
        p = self.root/"wine.log"
        stops = lp.Stops(p)
        p.write_bytes(b"x"*120 + b"Scan status changed from 7 to ")
        before = p.stat().st_ino
        self.assertFalse(stops.changed())
        p.write_bytes(b"8\n" + b"x"*220 + b"\n")
        self.assertEqual(before, p.stat().st_ino)
        self.assertFalse(stops.changed())
        p.write_bytes(PAUSE + b"x"*320 + b"\n")
        self.assertEqual(before, p.stat().st_ino)
        self.assertTrue(stops.changed())
        self.assertFalse(stops.changed())
        p.write_bytes(PAUSE)
        self.assertTrue(stops.changed())
        p.write_bytes(b"Scan status changed from 7 to ")
        self.assertFalse(stops.changed())
        p.rename(self.root/"old")
        p.write_bytes(b"8\n")
        self.assertFalse(stops.changed())

    def test_skipping_a_large_gap_does_not_complete_a_stale_line(self):
        p = self.root/"wine.log"
        stops = lp.Stops(p)
        p.write_bytes(b"Scan status changed from 7 to ")
        self.assertFalse(stops.changed())
        with p.open("ab") as stream:
            stream.write(b"gap" + b"8\n" + b"x"*((4 << 20)-2))
        self.assertFalse(stops.changed())
        with p.open("ab") as stream:
            stream.write(b"\n" + PAUSE)
        self.assertTrue(stops.changed())

    def test_watch_delayed_preview_and_final_recheck(self):
        clock = [0]
        attempts = []
        (self.root/"wine").mkdir()
        (self.root/"Logs").mkdir()
        # An immediate pause may already be in wine.log at the first poll.
        (self.root/"Logs/wine.log").write_bytes(PAUSE)
        complete = self.trace.read_bytes()
        self.trace.write_bytes(complete[:2*pr.RECORD.size])

        def delay(seconds):
            clock[0] += seconds
            if clock[0] > 20:
                self.fail("Watcher did not terminate")
            if clock[0] == 3:
                self.trace.write_bytes(complete[:4*pr.RECORD.size])
            if clock[0] == 7:
                folder, = self.root.glob("preview-*")
                self.assertIn("暂停预览", (folder/"timeline.html").read_text())
                (folder/"report.md").write_text("Keep this preview")
                self.trace.write_bytes(complete)

        def windows(base):
            self.assertEqual(base, self.root)
            attempts.append(clock[0])
            w = window()
            if clock[0] < 3:
                w.complete = False
            elif clock[0] < 7:
                w.peak_points = 87
            return [w]

        def processes():
            return {42: "/Fixture/BambuScanLauncher"} if clock[0] < 7 else {}

        with patch.object(lp, "BASE", self.root), patch.object(lp, "_scan_processes", side_effect=processes), \
                patch.object(lp, "read_windows", side_effect=windows), \
                patch.object(lp.time, "monotonic", side_effect=lambda: clock[0]), \
                patch.object(lp.time, "sleep", side_effect=delay), contextlib.redirect_stdout(io.StringIO()):
            lp.watch(self.root, LAUNCHED)
        self.assertGreaterEqual(attempts[0], 1)
        self.assertGreaterEqual(attempts[-1], 12)
        self.assertFalse(list(self.root.glob("partial-*")))
        preview, = self.root.glob("preview-*")
        self.assertEqual((preview/"report.md").read_text(), "Keep this preview")
        self.assertIn("点数峰值 87", (preview/"timeline.html").read_text())
        final, = self.root.glob("scan-*")
        self.assertIn("点数峰值 304", (final/"report.md").read_text())
        self.assertIn("最终报告", (final/"timeline.html").read_text())
        self.assertNotIn("暂停预览", (final/"timeline.html").read_text())

    def test_watch_restart_within_exit_grace_uses_old_window_only(self):
        (self.root/"wine").mkdir()
        clock = [0]
        reads = []

        def delay(seconds):
            clock[0] += seconds
            self.assertLessEqual(clock[0], 4, "Watcher followed the next launch")

        def processes():
            if clock[0] < 2:
                return {17: "/old/BambuScanLauncher"}
            if clock[0] < 4:
                return {}
            return {28: "/new/BambuScanLauncher"}

        def old_windows(base):
            self.assertEqual(base, self.root)
            self.assertLess(clock[0], 4, "Read new session logs after restart")
            reads.append(clock[0])
            return [window()]

        with patch.object(lp, "BASE", self.root), patch.object(lp, "_scan_processes", side_effect=processes), \
                patch.object(lp, "read_windows", side_effect=old_windows), \
                patch.object(lp.time, "monotonic", side_effect=lambda: clock[0]), \
                patch.object(lp.time, "sleep", side_effect=delay), contextlib.redirect_stdout(io.StringIO()):
            lp.watch(self.root, LAUNCHED)
        self.assertEqual(reads, [2])
        self.assertEqual(len(list(self.root.glob("scan-*"))), 1)
        self.assertTrue((self.root/"wine").is_dir())

    def test_watch_pid_change_between_polls_even_if_helper_stays_alive(self):
        (self.root/"wine").mkdir()
        (self.root/"Logs").mkdir()
        (self.root/"Logs/wine.log").write_bytes(PAUSE)
        clock = [0]
        launcher = "/Applications/Fixture.app/Contents/MacOS/BambuScanLauncher"

        def processes(*args, **kwargs):
            pid = 17 if clock[0] < 3 else 28
            return (f"{os.geteuid()}   {pid}  {launcher}\n"
                    f"{os.geteuid()}   88  /fixture/bambuscan-engine\n"
                    f"{os.geteuid()+1} 17  {launcher}\n")

        def delay(seconds):
            clock[0] += seconds
            self.assertLessEqual(clock[0], 3, "Watcher ignored the new launcher PID")

        with patch.object(lp, "BASE", self.root), patch.object(lp.sp, "check_output", side_effect=processes), \
                patch.object(lp, "read_windows", side_effect=[[window()]]) as read, \
                patch.object(lp.time, "monotonic", side_effect=lambda: clock[0]), \
                patch.object(lp.time, "sleep", side_effect=delay), contextlib.redirect_stdout(io.StringIO()):
            lp.watch(self.root, LAUNCHED)
        read.assert_called_once_with(self.root)
        self.assertEqual(len(list(self.root.glob("preview-*"))), 1)
        self.assertEqual(len(list(self.root.glob("scan-*"))), 1)
        self.assertTrue((self.root/"wine").is_dir())

    def test_launcher_sets_environment_for_one_session(self):
        def prepare(folder):
            (folder/"samples").mkdir()
            return Path("/Applications/Fixture.app"), tuned
        for tuned in (False, True):
            for chinese in (False, True):
                with patch.object(lp, "LIVE", self.root), patch.object(lp, "busy", return_value=False), \
                        patch.object(lp, "prepare", side_effect=prepare), patch.object(lp.sp, "run") as run, \
                        patch.object(lp, "chinese_paths", return_value=chinese), \
                        patch.object(lp, "watch") as watch, patch.object(lp.sys, "argv", ["tool", "--start"]), \
                        contextlib.redirect_stdout(io.StringIO()):
                    lp.main()
                folder, began = watch.call_args.args
                self.assertEqual(int((folder/"started").read_text()), began)
                self.assertEqual((folder/"configuration.txt").read_text().splitlines(),
                                 [f"tuned_usb_memory={int(tuned)}", f"chinese_paths={int(chinese)}"])
                command = run.call_args.args[0]
                self.assertEqual(command[0], "/usr/bin/open")
                self.assertIn(f"BAMBUSCAN_WINE_ROOT={folder/'wine'}", command)
                self.assertIn(f"S1_BRIDGE_TRACE_DIR={folder/'samples'}", command)
                self.assertIn("BAMBUSCAN_ASSUME_RAM_GB=16", command)
                self.assertEqual("S1_PHYSICAL_BUDGET=1" in command, tuned)
                self.assertEqual("LC_CTYPE=zh_CN.UTF-8" in command, chinese)
                self.assertEqual("LC_ALL=" in command, chinese)
                self.assertNotIn("-n", command)

    def test_preferred_language_only(self):
        for tag in ("zh-Hans-CN", "zh_CN", "zh-SG", "zh-Hant-TW", "ja", "en", ""):
            with patch.object(lp.sp, "check_output", side_effect=[b"languages", tag.encode()]):
                self.assertEqual(lp.chinese_paths(), tag in ("zh-Hans-CN", "zh_CN", "zh-SG"))
        with patch.object(lp.sp, "check_output", side_effect=OSError):
            self.assertFalse(lp.chinese_paths())

    def test_pinned_usb_and_memory_staged_as_pair(self):
        cache, dest = self.root/"cached"/"wine", self.root/"runtime"
        def paths(root):
            return [root/lp.BRIDGE_PATH.with_name(name) for name in lp.EXTRAS]
        pins = {name: (hashlib.sha256(b"base").hexdigest(), hashlib.sha256(name.encode()).hexdigest())
                for name in lp.EXTRAS}
        with patch.object(lp, "TUNED", cache), patch.object(lp, "EXTRAS", pins), \
                patch.object(lp.sp, "run") as check:
            self.assertFalse(lp.stage_extras(dest))
            for folder in (cache, dest):
                paths(folder)[0].parent.mkdir(parents=True)
            for path in paths(dest):
                path.write_bytes(b"base")
            a, b = paths(cache)
            a.write_bytes(a.name.encode())
            for state in ("missing", "wrong", "linked"):
                if state == "wrong":
                    b.write_bytes(b"wrong")
                elif state == "linked":
                    b.unlink()
                    b.symlink_to(a)
                with self.assertRaises(RuntimeError):
                    lp.stage_extras(dest)
                self.assertEqual([p.read_bytes() for p in paths(dest)], [b"base", b"base"])
            b.unlink()
            b.write_bytes(b.name.encode())
            self.assertTrue(lp.stage_extras(dest))
            self.assertEqual(check.call_count, 2)
            for p in paths(dest):
                self.assertEqual(p.read_bytes(), p.name.encode())

    def test_running_guard(self):
        with patch.object(lp.sp, "check_output", return_value=f"{os.getuid()} 123 C:\\BambuScan\\Bambu Scan.exe\n"):
            self.assertTrue(lp.busy())
        with patch.object(lp.sp, "check_output", return_value=f"{os.getuid()} 456 /Applications/S1ScanHelper\n"):
            self.assertFalse(lp.busy())
        with patch.object(lp, "busy", return_value=True), patch.object(lp, "prepare") as prepare, \
                patch.object(lp.sys, "argv", ["live_profile", "--start"]):
            with self.assertRaises(RuntimeError):
                lp.main()
            prepare.assert_not_called()


if __name__ == "__main__":
    unittest.main()
