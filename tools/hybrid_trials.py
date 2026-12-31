#!/usr/bin/env python3
"""Offline S1 hybrid blue-cross trials from one Wine log and its plugin directory.

Counts within a closed scan only. Cloud messages/s and matched index pairs/s
are stage throughputs over the full scan, including reacquisition. Neither is
the camera frame rate. Mean first-cloud size is a workload indicator,
not the final model point count. Blank fields mean unknown. No filenames in the CSV.
"""
import argparse
import csv
from datetime import datetime
from pathlib import Path
import re
import sys

if __package__:
    from .scan_trials import _lines, _second, _stamp, _states, _summary, _within
else:
    from scan_trials import _lines, _second, _stamp, _states, _summary, _within

FIELDS = ("trial", "source", "set_fps", "state_ms", "pause_ok", "pause_online",
          "point_peak", "cloud_messages", "cloud_hz", "cloud_gap_p95_ms", "mean_first_cloud_size",
          "match_ok", "match_fail", "longest_fail_run", "first_ok_ms",
          "paired_indices", "paired_hz", "coverage")
CLOUD = re.compile(r"\[plugin_identify_reconstruct_speckle\].*?real reconstruct cloud result: "
                   r"first_cloud_size: (\d{1,12}) second_cloud_size: \d{1,12}\s*$")
MATCH = re.compile(r"\[plugin_match_speckle\].*?match result=(true|false), color_image_frame_id:"
                   r"(-?\d{1,15}), alg_success_frame_index:(-?\d{1,15}),save_color_image_index:-?\d{1,15}\s*$")
POINT = re.compile(r"\[plugin_data_speckle\].*?AppendSpecklePointFrmae, frame index:"
                   r"(\d{1,15}) mode:rmpc1 size:\d{1,12}\s*$")


def events(lines, pattern):
    result = []
    for line in lines:
        m = pattern.search(line)
        if m:
            t = _stamp(line)
            if t is not None:
                result.append((t, *(int(v) if v not in ('true', 'false') else v == 'true'
                                    for v in m.groups())))
    result.sort(key=lambda x: x[0])
    return result


def summarize(wine, clouds, matches, points, floor=0):
    cloud = events(clouds, CLOUD)
    match = events(matches, MATCH)
    point = events(points, POINT)
    for n, trial in enumerate(_states(wine), 1):
        summary = _summary(n, trial, [], [], None, floor)
        row = {k: v for k, v in summary.items() if k in FIELDS}
        a, b = trial.start, trial.end
        if row['source'] != 'blue_cross_hybrid':
            yield dict(row, coverage='other_mode')
            continue
        if (a < floor or b is None or b <= a or trial.interrupted or trial.rates_changed
                or (trial.offline is not None and trial.offline <= b)):
            yield dict(row, coverage='invalid_interval')
            continue
        c, m, p = (_within(log, a, b) for log in (cloud, match, point))
        notes = []
        if not trial.pause or not trial.pause_online:
            notes.append('pause_unconfirmed')
        if c:
            row.update(cloud_messages=len(c), cloud_hz=round(1000 * len(c) / (b-a), 3),
                       mean_first_cloud_size=round(sum(x[1] for x in c)/len(c), 1))
            gaps = sorted(y[0]-x[0] for x, y in zip(c, c[1:]))
            if gaps:
                row['cloud_gap_p95_ms'] = gaps[(95 * len(gaps) - 1) // 100]
        else:
            notes.append('no_cloud_log')
        if m:
            good = [v for v in m if v[1]]
            longest = run = 0
            for _, ok, _, _ in m:
                run = 0 if ok else run + 1
                longest = max(longest, run)
            row.update(match_ok=len(good), match_fail=len(m)-len(good), longest_fail_run=longest)
            if good:
                row['first_ok_ms'] = good[0][0]-a
            ids = {v[3] for v in good}
            point_ids = {v[1] for v in p}
            # Both logs must independently account for every index exactly once.
            if (ids and min(ids) >= 0 and ids == point_ids and len(ids) == len(good) == len(p)
                    and max(ids) - min(ids) + 1 == len(ids)):
                row.update(paired_indices=len(ids), paired_hz=round(1000 * len(ids) / (b-a), 3))
            else:
                notes.append('unverified_indices')
        else:
            notes.append('no_match_log')
        yield dict(row, coverage=';'.join(notes) or 'ok')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--wine', type=Path, required=True)
    parser.add_argument('--session', type=Path, required=True)
    args = parser.parse_args()
    folder = args.session
    def plugin(name):
        path = folder / ('plugin_' + name + '_speckle.log')
        return _lines(path) if path.exists() else ()
    try:
        if not folder.is_dir() or not re.fullmatch(r'\d{8}_\d{6}', folder.name):
            raise ValueError('bad session')
        floor = _second(datetime.strptime(folder.name, "%Y%m%d_%H%M%S").isoformat(" "))
        rows = list(summarize(_lines(args.wine), plugin('identify_reconstruct'),
                              plugin('match'), plugin('data'), floor))
    except (ValueError, OSError, OverflowError):
        parser.error("Use a stable Wine log and a matching YYYYMMDD_HHMMSS plugin directory.")
    out = csv.DictWriter(sys.stdout, fieldnames=FIELDS, lineterminator="\n")
    out.writeheader()
    out.writerows(rows)
    return 0 if rows else 1


if __name__ == '__main__':
    raise SystemExit(main())
