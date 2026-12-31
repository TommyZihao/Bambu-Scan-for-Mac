"""Measure mesh and texture operations in Bambu Scan wine logs, in milliseconds.

One row per mesh start, including failures and incomplete trials. This measures
neither capture nor point-cloud fusion. Compare only matching input copies and
settings. The numeric source column follows argument order, without file paths.
"""
import argparse
import csv
from datetime import datetime
from hashlib import sha256
from pathlib import Path
import re
import sys

EVENT = re.compile(
    r"^\[(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d{3})\] \[\w+\] \[(\d+)\] "
    r"\[(PointService\.cpp:WrapData|MeshService\.cpp:ApplyTexture|WorkPoint\.cpp:WrapTextureCallback):\d+\] (.+)$")
MESH = re.compile(r"Wrap Point Data (\d+) (start|success|failed)\b(.*)", re.I)
TEXTURE = re.compile(r"Texture mesh data id:? (\d+) (start|success|failed)\b", re.I)
PROGRESS = re.compile(r"Wraptexture Progress Type: 65, Percentage: (\d{1,3}(?:\.\d+)?),")
# These SDK lines are buffered, have no thread ID and can be delayed. Only
# report a unique group when progress on this run corroborates the timers.
COSTS = ('local visibility detection', 'calc_optimal_view',
         'compute_local_color_param', 'optimize_seam_mesh_Rt')
COST = re.compile(r"(" + "|".join(map(re.escape, COSTS)) + r") cost: (\d+(?:\.\d+)?) *ms")
PARAM = "Texture data Param:"
FIELDS = ('state', 'mesh_ms', 'texture_ms', 'total_ms', 'mesh_settings', 'texture_settings')


def fingerprint(text):
    return sha256(text.strip().encode()).hexdigest()[:16] if text.strip() else ''


def ms(a, b):
    return (b - a) // datetime.resolution // 1000


def verified_costs(row):
    counters = row.pop('_counters', [])
    if tuple(key for key, _ in counters) != COSTS or 'steps' not in row:
        return
    times = {(a, b): elapsed for a, b, elapsed in row['steps']}
    visibility, view, color, seam = [v for _, v in counters]
    try:
        visibility_ms = times[51.975, 54.45]
        view_ms = times[66.825, 71.775]
        adjust_ms = times[71.775, 76.725]
    except KeyError:
        return
    # Allow for rounding, logging overhead, and extra work between callbacks.
    if (abs(visibility_ms - visibility) <= 5 and abs(view_ms - view) <= 5
            and 0 <= adjust_ms - (color + seam) <= 100):
        row['costs'] = [visibility, view, color, seam]


def trials(lines, *, texture_steps=False, texture_costs=False):
    texture_steps = texture_steps or texture_costs
    active = {}
    rows = []
    for line in lines:
        if '] [info] Working path: ' in line:
            active.clear()
            continue
        if texture_costs and ' cost: ' in line:
            timer = COST.fullmatch(line.strip())
            if timer:
                pending = [r for _, r, _, _ in active.values() if r['state'] == 'texture_incomplete']
                for r in pending:
                    if len(pending) != 1:
                        r['_ambiguous'] = True
                    r.setdefault('_counters', []).append((timer[1], float(timer[2])))
                continue
        if ('WrapData:' not in line and 'ApplyTexture:' not in line
                and not (texture_steps and 'WrapTextureCallback:' in line)):
            continue
        event = EVENT.match(line.rstrip())
        if not event:
            continue
        stamp, thread, service, message = event.groups()
        try:
            now = datetime.fromisoformat(stamp)
        except ValueError:
            continue
        mesh = service.startswith('PointService')
        match = (MESH if mesh else TEXTURE).match(message)
        if mesh and match and match[2].lower() == 'start':
            row = dict(state='mesh_incomplete', mesh_settings=fingerprint(match[3]))
            rows.append(row)
            active[thread] = (match[1], row, now, now)
            continue
        if thread not in active:
            continue
        ident, row, begin, prev = active[thread]
        if service.startswith('WorkPoint'):
            progress = PROGRESS.match(message)
            if progress and row['state'] == 'texture_incomplete':
                # 100% also occurs after a failure. Only commit the intervals
                # when ApplyTexture confirms success on the same thread.
                level = round(float(progress[1]), 3)
                old, then = row.get('_last', (0, prev))
                if level > 100 or level < old or now < then:
                    row['_invalid'] = True
                elif level > old:
                    row.setdefault('_steps', []).append((old, level, ms(then, now)))
                    row['_last'] = level, now
            continue
        if not mesh and message.startswith(PARAM) and row['state'] == 'texture_incomplete':
            row['texture_settings'] = fingerprint(message[len(PARAM):])
            continue
        if not match:
            continue
        action = match[2].lower()
        state = row['state']
        if match[1] != ident or now < prev:
            del active[thread]
            continue
        if mesh and state == 'mesh_incomplete' and action == 'success':
            row.update(state='mesh_only', mesh_ms=ms(begin, now))
        elif not mesh and state == 'mesh_only' and action == 'start':
            row.update(state='texture_incomplete')
        elif not mesh and state == 'texture_incomplete' and action == 'success':
            if texture_steps and now < row.get('_last', (0, prev))[1]:
                row['_invalid'] = True
            row.update(state='complete', texture_ms=ms(prev, now), total_ms=ms(begin, now))
            del active[thread]
            continue
        else:
            if action == 'failed':
                row['state'] = 'mesh_failed' if mesh else 'texture_failed'
            del active[thread]
            continue
        active[thread] = (ident, row, begin, now)
    if texture_steps:
        for row in rows:
            last = row.pop('_last', (0, None))
            invalid = row.pop('_invalid', False)
            steps = row.pop('_steps', [])
            if row['state'] == 'complete' and last[0] == 100 and not invalid:
                row['steps'] = steps
            if texture_costs:
                if row.pop('_ambiguous', False):
                    row.pop('_counters', None)
                verified_costs(row)
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('logs', type=Path, nargs='+')
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--texture-costs', action='store_true',
                      help='Show SDK timings in ms cross-checked against completed texture progress')
    mode.add_argument('--texture-steps', action='store_true',
                      help='Show intervals between progress callbacks for completed textures only')
    args = parser.parse_args()
    fields = ('from_pct', 'to_pct', 'elapsed_ms') if args.texture_steps else FIELDS
    if args.texture_costs:
        fields = ('visibility_ms', 'optimal_view_ms', 'local_color_ms', 'seam_ms')
    out = csv.DictWriter(sys.stdout, fieldnames=('source', 'trial', *fields))
    out.writeheader()
    for source, path in enumerate(args.logs, 1):
        with path.open(encoding='utf-8', errors='replace') as f:
            rows = trials(f, texture_steps=args.texture_steps, texture_costs=args.texture_costs)
            for number, row in enumerate(rows, 1):
                if args.texture_costs:
                    if 'costs' in row:
                        out.writerow(dict(source=source, trial=number, **dict(zip(fields, row['costs']))))
                elif args.texture_steps:
                    for step in row.get('steps', []):
                        out.writerow(dict(source=source, trial=number, **dict(zip(fields, step))))
                else:
                    out.writerow(dict(source=source, trial=number, **row))


if __name__ == '__main__':
    main()
