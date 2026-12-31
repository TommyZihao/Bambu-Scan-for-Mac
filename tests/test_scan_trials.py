"""Offline fixtures only. Run with python3 -B tests/test_scan_trials.py."""
import contextlib
import csv
from datetime import datetime, timedelta
import io
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.scan_trials import _lines, main, parse_trials, read_trials, write_csv


def line(ms, message, plugin=False):
    t = datetime(2032, 2, 29, 23, 59, 59) + timedelta(milliseconds=ms)
    prefix = "[2020] " if plugin else ""
    return f"{prefix}[{t.isoformat(' ', timespec='milliseconds')}] [info] {message}\r\n"


def state(ms, old, new):
    return line(ms, f"[WorkScan.cpp:SetScanStatus:12] Scan status changed from {old} to {new}")


def mode(ms=0, scan=4, light=2, laser=0):
    return line(ms, f"[ScanService.cpp:SetScanModelParam:123] scan_mode {scan}, curr_regist_mode 2, "
                    f"light_source_mode {light}, laser_line_mode {laser}")


def callback(ms, status=8, error=0, online="true"):
    return line(ms, f"Async scan pause finished: error_code={error}, scan_status={status}, "
                    f"online={online}, home_blocked=false")


def frame(ms, number):
    return line(ms, f"laser3d num(src) = 120, laser type str = kBlankBlue, frame id = {number}", True)


def marker(ms, number, count=3):
    return line(ms, f"mark_stitch num = {count}, frame id = {number}", True)


def fail(ms):
    return line(ms, "mark match fail, code = -34", True)


def point(ms, count):
    return line(ms, f"[SubWinScanInfoPanel.cpp:SlotUpdateScanPointCount:1] count={count}")


def toolbar(ms, online):
    return line(ms, f"[DeviceHomeSync] toolbar device status changed: status=1, online={online}, scan_status=7")


def offline(ms):
    return line(ms, "[KernelDevice.cpp:OnDeivceStatus:1] Device offline. Private value HIDDEN")


class TrialTests(unittest.TestCase):
    def test_frame_spacing_is_opt_in(self):
        wine = [mode(), state(100, 6, 7), state(5000, 7, 8)]
        stamps = [150 + 15 * i for i in range(20)] + [485]
        laser = [frame(t, i) for i, t in enumerate(stamps)]
        row, = parse_trials(wine, laser + [laser[-1]])
        self.assertEqual((row['p50_gap_ms'], row['p95_gap_ms'], row['p99_gap_ms'],
                          row['gaps_ge_50ms']), (15, 15, 50, 1))
        normal, extra = io.StringIO(), io.StringIO()
        write_csv([row], normal)
        write_csv([row], extra, cadence=True)
        self.assertNotIn('p99_gap_ms', normal.getvalue())
        self.assertIn('p99_gap_ms', extra.getvalue())
        one, = parse_trials(wine, laser[:1])
        self.assertNotIn('p99_gap_ms', one)

    def test_multiple_pauses_and_reused_ids(self):
        wine = [mode(), line(50, "Calling SDK to set frame rate: 60"), state(100, 6, 7),
                callback(110, 7), state(120, 7, 7), point(130, 20), point(800, 120),
                state(1400, 7, 8), callback(1500), point(1510, 99999),
                state(50000, 8, 7), callback(50001, 7), state(50150, 7, 8), callback(50200, error=-1)]
        laser = [frame(10, 1), frame(200, 1), frame(200, 1), frame(300, 3), frame(1200, 4),
                 frame(1500, 5), frame(50015, 1), frame(50065, 2)]
        match = [fail(1), marker(250, 1), marker(301, 3, 23), fail(400), marker(1210, 4),
                 marker(1211, 888, 99), fail(1600), marker(50040, 1), marker(50112, 2)]
        a, b = parse_trials(wine, laser, match)
        self.assertEqual((a["source"], a["frames"], a["frame_span_ms"], a["max_gap_ms"],
                          a["observed_fps"], a["last_to_exit_ms"], a["state_ms"]),
                         ("blue_cross_marker", 3, 1000, 900, "2.000", 200, 1300))
        self.assertEqual((a["tracking_failures"], a["marker_peak"], a["point_peak"]), (1, 23, 120))
        self.assertEqual((a["enter_from"], a["exit_to"], a["pause_ok"], a["pause_online"],
                          a["online_at_exit"], a["coverage"]), (6, 8, True, True, True, "ok"))
        self.assertEqual((b["enter_from"], b["set_fps"], b["pause_ok"], b["tracking_failures"]),
                         (8, 60, False, 0))
        self.assertNotIn("point_peak", b)
        self.assertEqual((b["frames"], b["observed_fps"]), (2, "20.000"))

    def test_offline_cuts_off_frames_and_tracks_growth(self):
        wine = [state(10, 6, 7), mode(20), line(21, "FrameRateValue: 20"),
                toolbar(30, "true"), point(75, 1), point(100, 3), point(600, 3),
                offline(1000), toolbar(1200, "false"), point(1300, 99),
                state(1500, 7, 8), callback(1600, online="false")]
        row, = parse_trials(wine, [frame(80, 1), frame(1100, 2)], [fail(90), fail(1001)])
        self.assertEqual((row["frames"], row["tracking_failures"], row["point_peak"]), (1, 1, 3))
        self.assertEqual((row["last_to_offline_ms"], row["offline_during_scan"],
                          row["last_point_growth_to_offline_ms"]), (920, True, 900))
        self.assertEqual((row["pause_ok"], row["online_at_exit"], row["pause_online"]), (True, False, False))
        self.assertNotIn("observed_fps", row)

    def test_disconnected_after_pause(self):
        wine = [mode(), state(5, 6, 7), callback(7, 7), state(500, 7, 8), callback(550),
                toolbar(900, "false"), offline(1000)]
        row, = parse_trials(wine, [frame(200, 11)])
        self.assertEqual((row["offline_during_scan"], row["last_to_offline_ms"], row["online_at_exit"]),
                         (False, 700, True))

    def test_hybrid_infrared_unknown_and_non_cross_do_not_use_old_laser(self):
        for setting, source in ((mode(scan=5), "blue_cross_hybrid"),
                                (mode(scan=2, light=0, laser=-1), "infrared"),
                                (mode(laser=1), "other"), (mode(light=1), "other"),
                                (line(0, "not a mode"), "unknown")):
            with self.subTest(source=source):
                wine = [mode(), state(1, 8, 0), setting, state(50, 6, 7), point(90, 100), state(120, 7, 8)]
                row, = parse_trials(wine, [frame(80, 1)], [fail(90)])
                self.assertEqual(row["source"], source)
                self.assertNotIn("frames", row)
                self.assertNotIn("tracking_failures", row)
                self.assertIsNone(row["pause_ok"])
                if source == "blue_cross_hybrid":
                    self.assertIn("no_laser_counter", row["coverage"])
                    self.assertEqual(row["point_peak"], 100)
                else:
                    self.assertNotIn("point_peak", row)

    def test_missing_data_does_not_look_like_zero(self):
        wine = [mode(), state(50, 6, 7), callback(52, 7), state(100, 7, 8)]
        for laser, note in (([frame(20, 22)], "no_laser"), ([frame(70, 13)], "no_match"),
                            ([frame(75, 1), frame(89, 1)], "frame_id_reset")):
            row, = parse_trials(wine, laser, [marker(80, 40)])
            self.assertIn(note, row["coverage"])
            self.assertIsNone(row["pause_ok"])
            self.assertNotIn("tracking_failures", row)
        partial, = parse_trials(wine, [frame(70, 1), frame(80, 2)], [marker(75, 1)])
        self.assertIn("partial_match", partial["coverage"])
        repeated, = parse_trials(wine, [frame(70, 1)], [marker(72, 1, 5), marker(74, 1, 4)])
        self.assertIn("partial_match", repeated["coverage"])
        self.assertEqual(repeated["marker_peak"], 5)

    def test_new_launch_forgets_previous_scan_and_its_mode(self):
        wine = [mode(), state(100, 6, 7), state(200, 7, 8), callback(210)]
        restarted = wine + [line(300, "[main.cpp:main:521] starting")]
        self.assertEqual(parse_trials(restarted, [frame(120, 1)]), [])
        row, = parse_trials(restarted + [state(330, 8, 7), state(400, 7, 8)],
                            [frame(120, 1), frame(350, 2)])
        self.assertEqual(row["source"], "unknown")
        self.assertNotIn("frames", row)

    def test_replaced_log_is_rejected(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            wine = root / "wine.log"
            wine.write_text(mode() + state(5, 6, 7))
            rows = _lines(wine)
            next(rows)
            replacement = root / "replacement.log"
            replacement.write_bytes(wine.read_bytes())
            replacement.replace(wine)
            with self.assertRaises(ValueError):
                list(rows)

    def test_interruption_stale_settings_and_invalid_timing(self):
        prefix = [mode(), line(0, "SetFrameRateValue: 60"), state(20, 6, 7)]
        for suffix, note in (([], "open"), ([state(45, 6, 8)], "interrupted"),
                             ([mode(42, 5), state(45, 7, 8)], "excluded"),
                             ([state(44, 0, 0)], "interrupted")):
            row, = parse_trials(prefix + suffix, [frame(40, 1)])
            self.assertNotIn("frames", row)
            self.assertIn(note, row["coverage"])
        stale, = parse_trials([mode(), state(20000, 6, 7), state(20100, 7, 8)], [frame(20050, 1)])
        self.assertEqual(stale["source"], "unknown")
        changed, = parse_trials(prefix + [line(50, "FrameRateValue: 20"), state(75, 7, 8)])
        self.assertIsNone(changed["set_fps"])
        self.assertIn("fps_changed", changed["coverage"])
        for invalid in (state(10, 7, 8), "Scan status changed from 7 to 8"):
            with self.assertRaises(ValueError):
                parse_trials(prefix + [invalid])

    def test_files_session_boundary_and_redaction(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            wine = root / "HIDDEN.log"
            wine.write_text("".join([mode(), state(10, 6, 7), offline(200), state(250, 7, 8)]))
            laser = root / "plugin_identify_reconstruct.log"
            match = root / "plugin_match.log"
            laser.write_text(frame(12, 123456789) + frame(40, 123456790).strip())
            match.write_text(marker(20, 123456789))
            rows = read_trials(wine, laser, match)
            self.assertEqual(rows[0]["frames"], 1)
            self.assertEqual(read_trials(wine, session=root), rows)
            csvout = io.StringIO()
            write_csv(rows, csvout)
            data = csvout.getvalue()
            self.assertEqual(list(csv.DictReader(io.StringIO(data)))[0]["pause_ok"], "")
            for private in ("HIDDEN", "2032-", "23:59:", "123456789", temp):
                self.assertNotIn(private, data)
            later = root / "20320301_000001"
            later.mkdir()
            copied = later / laser.name
            copied.write_bytes(laser.read_bytes())
            future, = read_trials(wine, session=later)
            self.assertIn("wrong_session", future["coverage"])
            self.assertNotIn("frames", future)
            with self.assertRaises(ValueError):
                read_trials(wine, copied, match)
            symlink = root / "linked.log"
            symlink.symlink_to(laser)
            with self.assertRaises(OSError):
                read_trials(wine, symlink, match)
            err = io.StringIO()
            out = io.StringIO()
            with contextlib.redirect_stderr(err), contextlib.redirect_stdout(out):
                self.assertEqual(main(["--wine", str(wine)]), 0)
                self.assertEqual(main(["--wine", str(root / "HIDDEN-missing.log")]), 2)
            self.assertIn("no_laser", out.getvalue())
            self.assertNotIn(temp, err.getvalue())
            self.assertNotIn("HIDDEN", err.getvalue())


if __name__ == "__main__":
    unittest.main()
