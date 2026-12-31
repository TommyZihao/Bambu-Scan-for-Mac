from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.hybrid_trials import summarize


def entry(t, msg):
    return f"[2026-12-30 13:00:00.{t:03}] [info] {msg}\n"


def state(t, a, b):
    return entry(t, f"Scan status changed from {a} to {b}")


def match(t, ok, n):
    return entry(t, f"[plugin_match_speckle] match result={str(ok).lower()}, color_image_frame_id:"
                    f"{t}, alg_success_frame_index:{n},save_color_image_index:-1")


def point(t, n, mode=1):
    return entry(t, f"[plugin_data_speckle] AppendSpecklePointFrmae, frame index:{n} mode:rmpc{mode} size:12")


def cloud(t):
    return entry(t, "[plugin_identify_reconstruct_speckle] real reconstruct cloud result: "
                    "first_cloud_size: 400 second_cloud_size: 0")


WINE = [entry(0, "scan_mode 5, curr_regist_mode 4, light_source_mode 2, laser_line_mode 0"),
        entry(10, "Calling SDK to set frame rate: 20"), state(100, 6, 7), state(600, 7, 8),
        entry(650, "Async scan pause finished: error_code=0, scan_status=8, online=true, home_blocked=false")]
MATCHES = [match(5, True, 1), match(190, False, -1), match(160, False, -1),
           match(350, True, 9), match(500, True, 10), match(660, False, 10)]
POINTS = [point(355, 9), point(356, 9, 2), point(510, 10)]


class HybridTests(unittest.TestCase):
    def test_reacquisition_and_cross_check(self):
        row, = summarize(WINE, [cloud(99), cloud(170), cloud(300), cloud(481)], MATCHES, POINTS)
        self.assertEqual((row['match_ok'], row['match_fail'], row['first_ok_ms'],
                          row['longest_fail_run']), (2, 2, 250, 2))
        self.assertEqual(row['mean_first_cloud_size'], 400)
        self.assertEqual((row['paired_indices'], row['paired_hz'], row['cloud_hz'],
                          row['cloud_gap_p95_ms'], row['coverage']), (2, 4, 6, 181, 'ok'))

    def test_missing_duplicate_or_gaps(self):
        for points in [[], POINTS[:1], POINTS + [point(511, 10)]]:
            row, = summarize(WINE, [], MATCHES, points)
            self.assertNotIn('paired_hz', row)
            self.assertNotIn('cloud_hz', row)
        row, = summarize(WINE, [], [match(200, True, 8), match(500, True, 10)],
                         [point(250, 8), point(540, 10)])
        self.assertNotIn('paired_hz', row)

    def test_no_cross_mode_or_incomplete_interval(self):
        for wine in [WINE[:3], [WINE[0].replace('scan_mode 5', 'scan_mode 4'), *WINE[1:]],
                     [*WINE[:3], entry(300, 'Calling SDK to set frame rate: 16'), *WINE[3:]],
                     [*WINE[:3], entry(370, '[KernelDevice.cpp:OnDeivceStatus:1] Device offline.'), *WINE[3:]]]:
            row, = summarize(wine, [cloud(200)], MATCHES, POINTS)
            self.assertNotIn('paired_hz', row)
        row, = summarize(WINE, [cloud(200)], MATCHES, POINTS, floor=10**16)
        self.assertNotIn('paired_hz', row)


if __name__ == '__main__':
    unittest.main()
