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


if __name__ == '__main__':
    unittest.main()
