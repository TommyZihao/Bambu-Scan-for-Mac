"""Drive one isolated macport meshing trial. Never point this at a user's prefix."""
import argparse
import os
from pathlib import Path
import re
import time

PROGRESS = re.compile(rb'Wraptexture Progress Type: 65, Percentage: ([0-9.]+),')
APPLY = re.compile(rb'Texture mesh data id:? (\d+) (start|success|failed)\b', re.I)
THREAD = re.compile(rb'^\[.*?\] \[\w+\] \[(\d+)\] ')


def control(log, folder, visibility, view, timeout=210):
    # Arm inside the preceding interval. The visibility request typically
    # shares its timestamp with 51.975%, which is too late for polling.
    target = folder / 'phase.txt'
    temp = folder / 'phase.next'
    if target.exists() or temp.exists():
        raise RuntimeError('Stale control file')
    end = time.monotonic() + timeout
    owner = current = None
    trace = folder / 'omp.tsv'
    offset = None
    partial = b''
    try:
        while time.monotonic() < end:
            # Close the window on the first acknowledgement. The next
            # phase can request a new team milliseconds after a callback.
            if offset is not None and trace.exists() and trace.stat().st_size > offset:
                target.unlink(missing_ok=True)
                offset = None
            chunk = log.read()
            if not chunk:
                time.sleep(0.02)
                continue
            *lines, partial = (partial + chunk).split(b'\n')
            for line in lines:
                th = THREAD.match(line)
                if not th:
                    continue
                if b'MeshService.cpp:ApplyTexture:' in line:
                    m = APPLY.search(line)
                    if m:
                        key = (th[1], m[1])
                        if m[2].lower() == b'start':
                            if owner is not None:
                                raise RuntimeError('Overlapping texture jobs')
                            owner = key
                        elif owner == key:
                            return m[2].lower() == b'success'
                if not owner or th[1] != owner[0] or b'WorkPoint.cpp:WrapTextureCallback:' not in line:
                    continue
                m = PROGRESS.search(line)
                if not m:
                    continue
                level = round(float(m[1]), 3)
                limit = visibility if level in (49.5, 51.975) else view if level == 66.825 else 30
                if limit == current:
                    continue
                offset = None
                if limit == 30:
                    target.unlink(missing_ok=True)
                else:
                    with temp.open('xb') as staged:
                        staged.write(str(limit).encode('ascii'))
                    offset = trace.stat().st_size if trace.exists() else 0
                    os.replace(temp, target)
                current = limit
                print(level, limit, flush=True)
        raise TimeoutError('Texture did not complete')
    finally:
        target.unlink(missing_ok=True)
        temp.unlink(missing_ok=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('visibility', 'view'):
        parser.add_argument('--' + name, type=int, choices=(12, 16, 30), default=30)
    parser.add_argument('--next', action='store_true', help='Ignore operations already logged')
    args = parser.parse_args()
    base = Path.cwd()
    work = base / 'work'
    if (not (base / 'isolated.sb').is_file() or work.resolve() != work
            or (base / 'wine/dosdevices/d:').resolve() != work):
        parser.error('Expected an isolated benchmark directory')
    with open('test.log', 'rb') as log:
        if args.next:
            log.seek(0, os.SEEK_END)
        raise SystemExit(0 if control(log, work, args.visibility, args.view) else 1)
