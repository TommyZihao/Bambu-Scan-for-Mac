"""Offline tests for the one-session diagnostic tool. No hardware or app access."""
import contextlib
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


def window():
    frames = [T, T+10*MS, T+10*MS, T+20*MS]
    return Window(T, frames[-1], frames, True, 2, 304, 8, T-3*MS, T+150*MS,
                  {-3: 1, -21: 1}, [(T, 0), (T+10*MS, 1)])


def sample(offset, ns, units, kind, error=0):
    return (T+offset*MS, ns, units, kind, error)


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
                lp.render(self.root, [window()], T-1000, done)
        folders = list(self.root.glob("scan-*"))
        self.assertEqual(len(folders), 1)
        for name in ("report.md", "timeline.html", "frames.csv"):
            text = (folders[0]/name).read_text()
            self.assertNotIn(str(T), text)
            self.assertNotIn(str(self.root), text)
        self.assertIn("按帧号", (folders[0]/"report.md").read_text())
        self.assertIn("输入 4 帧", (folders[0]/"timeline.html").read_text())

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
        p.write_bytes(b"Scan status changed from 7 to 0\nnew\n")
        # In-place edits are not new events.
        self.assertFalse(stops.changed())

    def test_launcher_sets_environment_for_one_session(self):
        def prepare(folder):
            (folder/"samples").mkdir()
            return Path("/Applications/Fixture.app")
        with patch.object(lp, "LIVE", self.root), patch.object(lp, "busy", return_value=False), \
                patch.object(lp, "prepare", side_effect=prepare), patch.object(lp.sp, "run") as run, \
                patch.object(lp, "watch") as watch, patch.object(lp.sys, "argv", ["tool", "--start"]), \
                contextlib.redirect_stdout(io.StringIO()):
            lp.main()
        folder, began = watch.call_args.args
        self.assertEqual(int((folder/"started").read_text()), began)
        command = run.call_args.args[0]
        self.assertEqual(command[0], "/usr/bin/open")
        self.assertIn(f"BAMBUSCAN_WINE_ROOT={folder/'wine'}", command)
        self.assertIn(f"S1_BRIDGE_TRACE_DIR={folder/'samples'}", command)
        self.assertIn("BAMBUSCAN_ASSUME_RAM_GB=16", command)
        self.assertNotIn("-n", command)

    def test_running_guard(self):
        with patch.object(lp.sp, "check_output", return_value=f"{os.getuid()} C:\\BambuScan\\Bambu Scan.exe\n"):
            self.assertTrue(lp.busy())
        with patch.object(lp.sp, "check_output", return_value=f"{os.getuid()} /Applications/S1ScanHelper\n"):
            self.assertFalse(lp.busy())
        with patch.object(lp, "busy", return_value=True), patch.object(lp, "prepare") as prepare, \
                patch.object(lp.sys, "argv", ["live_profile", "--start"]):
            with self.assertRaises(RuntimeError):
                lp.main()
            prepare.assert_not_called()


if __name__ == "__main__":
    unittest.main()
