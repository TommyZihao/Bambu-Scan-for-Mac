"""Small, synthetic Bambu Scan mesh/texture log fixtures."""
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.model_trials import trials


def msg(ms, value, thread=7):
    source = "PointService.cpp:WrapData" if value.startswith('Wrap') else "MeshService.cpp:ApplyTexture"
    return f"[2030-01-01 00:00:00.{ms:03}] [info] [{thread}] [{source}:161] {value}\r\n"


START = msg(0, "Wrap Point Data 3 start, simplify:70")
MESH = msg(30, "Wrap Point Data 3 success")
COLOR = msg(32, "Texture mesh data id 3 start")
DONE = msg(99, "Texture mesh data id: 3 Success, texture data id: 3")


class ModelTrials(unittest.TestCase):
    def test_stages(self):
        row, = trials([START, MESH, COLOR, msg(35, "Texture data Param:skin_smoothing:0"), DONE])
        self.assertEqual((row['state'], row['mesh_ms'], row['texture_ms'], row['total_ms']),
                         ('complete', 30, 67, 99))
        self.assertIn('texture_settings', row)
        self.assertNotIn('simplify', str(row))

    def test_texture_steps_require_confirmed_success(self):
        def progress(t, pct, thread=7):
            return msg(t, f"Wraptexture Progress Type: 65, Percentage: {pct},", thread).replace(
                "PointService.cpp:WrapData", "WorkPoint.cpp:WrapTextureCallback")
        seq = [START, MESH, COLOR, progress(32, 0), progress(36, 20, 8),
               progress(55, 51.97499999), progress(58, 51.975), progress(90, 100)]
        row, = trials(seq + [DONE], texture_steps=True)
        self.assertEqual(row['steps'], [(0, 51.975, 23), (51.975, 100, 35)])
        for extra in ([], [msg(99, 'Texture mesh data id: 3 Failed, error:42')],
                      [progress(95, 10), DONE], [DONE.replace('.099', '.089')]):
            row, = trials(seq + extra, texture_steps=True)
            self.assertNotIn('steps', row)
            self.assertFalse(any(k.startswith('_') for k in row))
        self.assertNotIn('steps', trials(seq + [DONE])[0])

    def test_costs_need_unambiguous_completed_intervals(self):
        def progress(t, pct):
            return msg(t, f"Wraptexture Progress Type: 65, Percentage: {pct},").replace(
                "PointService.cpp:WrapData", "WorkPoint.cpp:WrapTextureCallback")
        seq = [START, MESH, COLOR, progress(35, 51.975), progress(45, 54.45),
               progress(55, 66.825), progress(65, 71.775), progress(85, 76.725),
               progress(90, 100)]
        counters = ['local visibility detection cost: 9.9 ms', 'calc_optimal_view cost: 10 ms',
                    'compute_local_color_param cost: 4 ms', 'optimize_seam_mesh_Rt cost: 14 ms']
        row, = trials(seq + counters + [DONE], texture_costs=True)
        self.assertEqual(row['costs'], [9.9, 10, 4, 14])
        other = [x.replace('[7]', '[8]') for x in (START, MESH, COLOR)]
        for extra in (counters, counters[1:] + [DONE], counters * 2 + [DONE],
                      other + counters + [DONE], [counters[0].replace('9.9', '100')] + counters[1:] + [DONE],
                      counters + [msg(99, 'Texture mesh data id: 3 Failed, error:8589930500')]):
            for r in trials(seq + extra, texture_costs=True):
                self.assertNotIn('costs', r)
                self.assertFalse(any(k.startswith('_') for k in r))

    def test_preserve_failures(self):
        rows = trials([START, msg(10, 'Wrap Point Data 3 Failed, error: 4'), START, MESH, COLOR])
        self.assertEqual([r['state'] for r in rows], ['mesh_failed', 'texture_incomplete'])
        self.assertTrue(all('total_ms' not in r for r in rows))

    def test_no_inferred_success(self):
        for last in [DONE.replace('[7]', '[8]'), DONE.replace('id: 3','id: 4'),
                     DONE.replace('.099', '.031'), 'noisy line']:
            row, = trials([START, MESH, COLOR, last])
            self.assertNotIn('total_ms', row)
        self.assertEqual(trials([START, MESH, DONE])[0]['state'], 'mesh_only')

    def test_restart_never_pairs_reused_ids(self):
        restart = "[2030-01-01 00:00:00.049] [info] Working path: PRIVATE"
        row, = trials([START, MESH, COLOR, restart, DONE])
        self.assertEqual(row['state'], 'texture_incomplete')
        self.assertNotIn('PRIVATE', str(row))

    def test_new_attempt(self):
        rows = trials([START, START.replace(':70', ':45'), MESH, COLOR, DONE])
        self.assertNotEqual(rows[0]['mesh_settings'], rows[1]['mesh_settings'])
        self.assertEqual([r['state'] for r in rows], ['mesh_incomplete', 'complete'])


if __name__ == '__main__':
    unittest.main()
