"""Run and audit an eight-request thread plan in an isolated texture lab."""
import argparse
import os
from pathlib import Path
import re
import sys
import time

if __package__:
    from ..model_trials import EVENT, PROGRESS, TEXTURE, trials
else:
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    from model_trials import EVENT, PROGRESS, TEXTURE, trials

# Empirical call positions for 01.00.00.50. Call 7 can precede 76.725%.
WINDOWS = ((51.975, 54.45), (61.875, 66.825), (66.825, 71.775),
           (71.775, 76.725), (71.775, 76.725), (71.775, 76.725),
           (71.775, 81.675), (89.1, 91.575))
CALL = re.compile(r'(\d\d:\d\d:\d\d\.\d{3}) set (\d+) 30 (\d+)')


def encode(number, limits):
    if (type(number) is not int or not 1 <= number <= 9999 or len(limits) != 8
            or any(type(n) is not int or n not in (12, 16, 24, 30) for n in limits)):
        raise ValueError('Expected trial 1..9999 and eight limits of 12, 16, 24 or 30')
    return ('%04d' % number + ''.join(map(str, limits))).encode('ascii')


def audit(lines, trace, limits):
    """Validate one complete trial and its own new trace lines only."""
    rows = trials(lines, texture_costs=True)
    if (len(rows) != 1 or 'costs' not in rows[0] or not rows[0].get('texture_settings')
            or not rows[0].get('mesh_settings')):
        raise ValueError('Require a single completed trial with corroborated timers')
    owner = None
    times = {}
    for line in lines:
        hit = EVENT.match(line)
        if not hit:
            continue
        stamp, thread, service, message = hit.groups()
        mesh = TEXTURE.match(message) if service.startswith('MeshService') else None
        if mesh and mesh[2].lower() == 'start':
            if owner:
                raise ValueError('Overlapping texture operations')
            owner = thread
        if owner == thread and service.startswith('WorkPoint'):
            progress = PROGRESS.match(message)
            if progress:
                times.setdefault(round(float(progress[1]), 3), stamp[11:])
    if len(trace) != len(WINDOWS) or len(limits) != len(WINDOWS):
        raise ValueError('Unexpected team request count')
    previous = ''
    for record, limit, (lo, hi) in zip(trace, limits, WINDOWS):
        hit = CALL.fullmatch(record.strip())
        if not hit or hit[2] != owner or int(hit[3]) != limit:
            raise ValueError('Wrong worker, requested or applied thread count')
        if (lo not in times or hi not in times or previous > hit[1]
                or not times[lo] <= hit[1] <= times[hi]):
            raise ValueError('Call outside expected interval or clock rollover')
        previous = hit[1]
    return rows[0]


def run(folder, number, limits, timeout):
    work = folder / 'work'
    if (not (folder / 'isolated.sb').is_file() or work.resolve() != work
            or (folder / 'wine/dosdevices/d:').resolve() != work):
        raise ValueError('Expected isolated benchmark directory')
    flag = work / 'phase.txt'
    trace = work / 'omp.tsv'
    log = folder / 'test.log'
    if log.is_symlink() or trace.is_symlink() or (work / 'phase.next').exists():
        raise ValueError('Expect local log files and no pending plan')
    data = encode(number, limits)
    start = trace.stat().st_size if trace.exists() else 0
    with log.open('rb') as stream:
        stream.seek(0, os.SEEK_END)
        out = flag.open('xb')
        try:
            with out:
                out.write(data)
            print('Ready for one mesh and texture job', flush=True)
            until = time.monotonic() + timeout
            pending = b''
            lines = []
            while time.monotonic() < until:
                chunk = stream.read(65536)
                if not chunk:
                    time.sleep(.1)
                    continue
                *batch, pending = (pending + chunk).split(b'\n')
                for raw in batch:
                    line = raw.decode('utf-8', errors='replace').rstrip('\r')
                    if ' cost: ' in line or 'WrapData:' in line or 'ApplyTexture:' in line or 'WrapTextureCallback:' in line:
                        lines.append(line)
                    event = EVENT.match(line)
                    if not event or not event[3].startswith('MeshService'):
                        continue
                    result = TEXTURE.match(event[4])
                    if result and result[2].lower() == 'failed':
                        raise ValueError('Texture operation failed')
                    if result and result[2].lower() == 'success':
                        with trace.open('rb') as f:
                            f.seek(start)
                            return audit(lines, f.read().decode('ascii').splitlines(), limits)
            raise TimeoutError('No completed texture job')
        finally:
            flag.unlink(missing_ok=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('number', type=int)
    parser.add_argument('limits', type=int, nargs=8)
    args = parser.parse_args()
    result = run(Path.cwd(), args.number, args.limits, 300)
    print({key: result[key] for key in ('mesh_settings', 'texture_settings', 'texture_ms', 'total_ms', 'costs')})
