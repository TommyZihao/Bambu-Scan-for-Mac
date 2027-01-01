"""Offline checks for the isolated, opt-in texture experiment."""
from contextlib import redirect_stdout
import io
from pathlib import Path
import sys
from types import SimpleNamespace
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.texture_lab.control import control
from tools.texture_lab.plan import audit, encode, run


def event(message, worker=7):
    service = 'WorkPoint.cpp:WrapTextureCallback' if message.startswith('Wrap') else 'MeshService.cpp:ApplyTexture'
    return f'[2026-01-01 00:00:00.100] [info] [{worker}] [{service}:1] {message}\r\n'.encode()


def progress(level, worker=7):
    return event(f'Wraptexture Progress Type: 65, Percentage: {level},', worker)


START = event('Texture mesh data id 3 start')
SUCCESS = event('Texture mesh data id: 3 Success')
FAILED = event('Texture mesh data id: 3 Failed')


class PhaseControlTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.flag = self.folder / 'phase.txt'
        self.seen = []

    def drive(self, *chunks):
        data = iter(chunks)

        def read():
            self.seen.append(self.flag.read_bytes() if self.flag.exists() else None)
            return next(data)

        with redirect_stdout(io.StringIO()):
            return control(SimpleNamespace(read=read), self.folder, 12, 16)

    def test_intervals_and_partial_lines(self):
        p = progress(49.5)
        self.assertTrue(self.drive(START, p[:23], p[23:], progress(51.975),
                                   progress(54.45, 8), progress(54.45), progress(66.825),
                                   progress(71.775), SUCCESS))
        self.assertEqual(self.seen, [None, None, None, b'12', b'12', b'12', None, b'16', None])
        self.assertFalse(self.flag.exists())

    def test_request_consumed_before_next_progress(self):
        chunks = iter([START + progress(66.825), b'busy\n', b'busy\n', SUCCESS])
        def read():
            self.seen.append(self.flag.exists())
            if self.flag.exists():
                (self.folder / 'omp.tsv').write_bytes(b'00:00:00.100 set 7 30 16\n')
            return next(chunks)
        with redirect_stdout(io.StringIO()):
            self.assertTrue(control(SimpleNamespace(read=read), self.folder, 12, 16))
        self.assertEqual(self.seen, [False, True, False, False])

    def test_failure_and_overlap_disarm(self):
        self.assertFalse(self.drive(START + progress(49.5), FAILED))
        self.assertFalse(self.flag.exists())
        with self.assertRaises(RuntimeError):
            self.drive(START + progress(49.5), START)
        self.assertFalse(self.flag.exists())

    def test_preexisting_file_untouched(self):
        self.flag.write_bytes(b'old')
        with self.assertRaises(RuntimeError):
            self.drive(START)
        self.assertEqual(self.flag.read_bytes(), b'old')


class PlanTests(unittest.TestCase):
    limits = [24, 30, 16, 30, 30, 30, 30, 30]

    def setUp(self):
        def record(ms, text, service='MeshService.cpp:ApplyTexture'):
            return f'[2026-01-01 00:00:00.{ms:03}] [info] [7] [{service}:1] {text}'

        self.lines = [
            record(1, 'Wrap Point Data 3 start, simplify:70', 'PointService.cpp:WrapData'),
            record(2, 'Wrap Point Data 3 success', 'PointService.cpp:WrapData'),
            record(3, 'Texture mesh data id 3 start'),
            record(4, 'Texture data Param:color_image_enhancement: 2'),
        ]
        self.lines += [record(i*10, f'Wraptexture Progress Type: 65, Percentage: {x},',
                              'WorkPoint.cpp:WrapTextureCallback')
                       for i, x in enumerate((51.975, 54.45, 61.875, 66.825, 71.775, 76.725,
                                              81.675, 89.1, 91.575, 100), 1)]
        self.lines += ['local visibility detection cost: 10 ms', 'calc_optimal_view cost: 10 ms',
                       'compute_local_color_param cost: 1 ms', 'optimize_seam_mesh_Rt cost: 9 ms',
                       record(101, 'Texture mesh data id: 3 Success')]
        self.trace = [f'00:00:00.{ms:03} set 7 30 {n}' for ms, n in
                      zip((10, 30, 41, 50, 51, 52, 59, 80), self.limits)]

    def test_encode(self):
        self.assertEqual(encode(3, self.limits), b'00032430163030303030')
        for i, values in [(0, self.limits), (10000, self.limits), (1, [30]*7), (1, [32]*8)]:
            with self.assertRaises(ValueError):
                encode(i, values)

    def test_validate_calls(self):
        self.assertEqual(audit(self.lines, self.trace, self.limits)['texture_ms'], 98)
        for calls in [self.trace[:-1], self.trace + self.trace[:1],
                      [self.trace[0].replace('010', '021')] + self.trace[1:],
                      [self.trace[0].replace('set 7', 'set 8')] + self.trace[1:],
                      [self.trace[0].replace('24', '16')] + self.trace[1:],
                      self.trace[:3] + self.trace[3:6][::-1] + self.trace[6:]]:
            with self.assertRaises(ValueError):
                audit(self.lines, calls, self.limits)
        for data in [self.lines[:-1], self.lines * 2, self.lines[:4] + self.lines[5:]]:
            with self.assertRaises(ValueError):
                audit(data, self.trace, self.limits)

    def test_isolation_and_disarm(self):
        with tempfile.TemporaryDirectory() as temp, redirect_stdout(io.StringIO()):
            root = Path(temp).resolve()
            work = root / 'work'
            work.mkdir()
            (root / 'test.log').touch()
            (root / 'isolated.sb').touch()
            with self.assertRaises(ValueError):
                run(root, 1, self.limits, 0)
            drive = root / 'wine/dosdevices/d:'
            drive.parent.mkdir(parents=True)
            drive.symlink_to(work)
            with self.assertRaises(TimeoutError):
                run(root, 1, self.limits, 0)
            flag = work / 'phase.txt'
            self.assertFalse(flag.exists())
            flag.write_bytes(b'old')
            with self.assertRaises(FileExistsError):
                run(root, 1, self.limits, 0)
            self.assertEqual(flag.read_bytes(), b'old')


if __name__ == '__main__':
    unittest.main()
