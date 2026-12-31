#!/usr/bin/env python3
"""Offline S1 blue-light trials. Python 3.9+, no third-party dependencies.

Use --wine FILE for an archived wine.log. By default read the current wine.log.
Add --session DIR (one plugin log directory) or --laser FILE --match FILE.
CSV goes to stdout. Empty cells mean unknown, not zero. Durations are in ms.
Only state 7 brackets a trial; gaps and missing frame IDs never create frames.
Only SDK 4/2/0 (blue_cross_marker) uses these two plugin logs. SDK 5/2/0
(blue_cross_hybrid) has no comparable laser counters. Its UI point peak and
last observed point-count increase come directly from wine.log, not frames.
In a concatenated log, the latest macport 0.1.2 startup starts a new session.
Observed FPS uses (distinct reconstruction frames - 1) / first-to-last span.
With --cadence, nearest-rank percentiles and gaps >=50 ms use consecutive
reconstruction timestamps only. These are log intervals, not display latency.
Failure messages aren't dropped frames. State 8 alone doesn't prove a pause.
The offline delay starts at the last reconstruction frame and may include an
intentional pause. Check offline_during_scan before interpreting that delay.
"""
import argparse
from bisect import bisect_left, bisect_right
import csv
from dataclasses import dataclass
from datetime import datetime
from functools import lru_cache
import os
from pathlib import Path
import re
import stat
import sys
from typing import Optional

FIELDS = (
    "trial", "source", "scan_mode", "light_source_mode", "laser_line_mode", "regist_mode",
    "set_fps", "enter_from", "exit_to", "state_ms", "pause_ok", "pause_online",
    "online_at_exit", "frames", "frame_span_ms", "observed_fps", "max_gap_ms",
    "tracking_failures", "marker_peak", "point_peak", "last_to_exit_ms",
    "offline_during_scan", "last_to_offline_ms", "last_point_growth_to_offline_ms", "coverage",
)
CADENCE = ("p50_gap_ms", "p95_gap_ms", "p99_gap_ms", "gaps_ge_50ms")
_CLOCK = re.compile(r"^(?:\[\d+\] )?\[(2[0-9]{3}-\d\d-\d\d \d\d:\d\d:\d\d)\.(\d{3})\]")
_STATUS = re.compile(r"Scan status changed from (\d{1,3}) to (\d{1,3})$")
_CALLBACK = re.compile(r"Async scan pause finished: error_code=(-?\d+), scan_status=(\d{1,3}), "
                       r"online=(true|false), home_blocked=(true|false)$")
_MODE = re.compile(r"\b(scan_mode|light_source_mode|laser_line_mode|curr_regist_mode) (-?\d{1,3})(?=[,\s]|$)")
_RATE = re.compile(r"(?:Calling SDK to set frame rate:|FrameRateValue:|SetFrameRateValue:)\s*(\d{1,3})$")
_POINT = re.compile(r"SlotUpdateScanPointCount:\d+\].*? count=(\d{1,12})(?=[,\s]|$)")
_FRAME = re.compile(r"\bframe id = (\d{1,15})(?=[,\s]|$)")
_LASER = re.compile(r"\blaser3d num\(src\) = \d{1,15}(?=[,\s]|$)")
_MARK = re.compile(r"\bmark_stitch num = (\d{1,8})(?=[,\s]|$)")
_FAIL = re.compile(r"\bmark match fail, code =\s*-?\d{1,15}(?=[,\s]|$)")
_ONLINE = re.compile(r"(?:^|, )online=(true|false)(?=,|$)")
_TOOLBAR = "[DeviceHomeSync] toolbar device status changed: "


@lru_cache(maxsize=128)
def _second(text):
    d = datetime.fromisoformat(text)
    return ((d.toordinal() * 24 + d.hour) * 60 + d.minute) * 60000 + d.second * 1000


def _stamp(line):
    found = _CLOCK.match(line)
    if found:
        try:
            return _second(found[1]) + int(found[2])
        except ValueError:
            pass
    return None


@dataclass
class _Trial:
    start: int
    previous: int
    mode: Optional[tuple]
    rate: Optional[int]
    online: Optional[bool]
    end: Optional[int] = None
    target: Optional[int] = None
    offline: Optional[int] = None
    pause: Optional[bool] = None
    pause_online: Optional[bool] = None
    peak: Optional[int] = None
    mixed: bool = False
    interrupted: bool = False
    rates_changed: bool = False
    growth: Optional[int] = None


def _states(lines):
    """Only retain the current mode/rate, reset on project exit or disconnect."""
    trials = []
    active = last = mode = rate = online = previous_status_time = None
    for raw in lines:
        line = raw.rstrip()
        t = _stamp(line)
        if t is not None and "[main.cpp:main:521]" in line:
            trials.clear()
            active = last = mode = rate = online = previous_status_time = None
            continue
        if "Scan status changed from " in line:
            status = _STATUS.search(line)
            if not status or t is None or (previous_status_time is not None and t < previous_status_time):
                raise ValueError("invalid transition")
            previous_status_time = t
            before, after = map(int, status.groups())
            if before == after:
                if after == 0:
                    mode = rate = online = last = None
                    if active:
                        active.interrupted = True
                        active = None
                continue
            if active is not None:
                if before == 7:
                    active.end, active.target = t, after
                    last = active
                else:
                    active.interrupted = True
                    last = None
                active = None
            elif before == 7:
                last = None
            if after == 7:
                # Never reuse an earlier project's settings. A direct 8 -> 7
                # continuation can retain its configuration across a long pause.
                resume = before == 8 and last is not None and last.target == 8
                def recent(setting):
                    if setting and (resume or 0 <= t - setting[0] <= 15000):
                        return setting[1]
                    return None
                active = _Trial(t, before, recent(mode), recent(rate), online)
                trials.append(active)
                last = None
            elif after != 8:
                last = None
            if after == 0:
                mode = rate = None
            continue
        if t is None:
            continue
        if "light_source_mode " in line and "scan_mode " in line:
            items = _MODE.findall(line)
            values = dict(items)
            current = None
            if len(items) == len(values) and {"scan_mode", "light_source_mode"} <= values.keys():
                current = tuple(int(values[k]) if k in values else None for k in
                                ("scan_mode", "light_source_mode", "laser_line_mode", "curr_regist_mode"))
            mode = (t, current)
            if active and t >= active.start:
                if active.mode is None and t - active.start <= 3000:
                    active.mode = current
                elif active.mode != current:
                    active.mixed = True
            continue
        fps = _RATE.search(line)
        if fps and 0 < int(fps[1]) <= 240:
            rate = (t, int(fps[1]))
            if active and t >= active.start:
                if active.rate is None and t - active.start <= 3000:
                    active.rate = rate[1]
                elif active.rate != rate[1]:
                    active.rates_changed = True
            continue
        callback = _CALLBACK.search(line)
        if callback:
            code, state, connected, blocked = callback.groups()
            if state == "7" and active and t >= active.start and code == "0":
                active.online = online = connected == "true"
            elif last and last.target == 8 and 0 <= t - last.end <= 15000 and state != "7":
                last.pause_online = online = connected == "true"
                last.pause = code == "0" and state == "8" and blocked == "false"
                if not online:
                    mode = rate = None
            continue
        if _TOOLBAR in line:
            flags = _ONLINE.findall(line.split(_TOOLBAR, 1)[1])
            if len(flags) != 1:
                continue
            online = flags[0] == "true"
        elif re.search(r"(?:OnDeivceStatus:\d+\] |^\[[^\]]+\] )Device offline\.", line):
            online = False
        else:
            if active and t >= active.start and active.offline is None:
                point = _POINT.search(line)
                if point:
                    count = int(point[1])
                    if active.peak is not None and count > active.peak:
                        active.growth = t
                    active.peak = max(active.peak or 0, count)
            continue
        if active and t >= active.start:
            active.online = online
        if online is False:
            target = active or last
            if target and t >= (target.end or target.start) and target.offline is None:
                target.offline = t
            rate = mode = None
    return trials


def _plugin(lines, laser):
    rows = []
    for raw in lines:
        if laser:
            if "laser3d num(src)" not in raw:
                continue
            frame = _FRAME.search(raw)
            if not frame or not _LASER.search(raw):
                continue
            item = int(frame[1]), 0
        elif "mark match fail, code =" in raw:
            if not _FAIL.search(raw):
                continue
            item = -1, 0
        elif "mark_stitch num =" in raw:
            marker, frame = _MARK.search(raw), _FRAME.search(raw)
            if not marker or not frame:
                continue
            item = int(frame[1]), int(marker[1])
        else:
            continue
        t = _stamp(raw)
        if t is not None:
            rows.append((t, *item))
    return sorted(rows)


def _within(rows, begin, end):
    return rows[bisect_left(rows, (begin,)):bisect_right(rows, (end, float("inf")))]


def _summary(n, trial, frames, tracking, next_start, session_start):
    scan, light, laser, registration = trial.mode or (None,) * 4
    source = {(4, 2, 0): "blue_cross_marker", (5, 2, 0): "blue_cross_hybrid"}.get(
        (scan, light, laser), "infrared" if light == 0 else "other" if light is not None else "unknown")
    if trial.mixed:
        source = "mixed"
    row = dict(trial=n, source=source, enter_from=trial.previous, exit_to=trial.target,
               scan_mode=scan, light_source_mode=light, laser_line_mode=laser, regist_mode=registration,
               set_fps=None if trial.rates_changed else trial.rate,
               state_ms=None if trial.end is None else trial.end - trial.start,
               pause_ok=trial.pause, pause_online=trial.pause_online,
               online_at_exit=trial.online if trial.end is not None else None)
    notes = []
    if trial.end is None:
        notes.append("interrupted" if trial.interrupted else "open")
    elif trial.target == 8 and trial.pause is None:
        notes.append("pause_unconfirmed")
    if trial.offline is not None:
        row["offline_during_scan"] = trial.end is None or trial.offline <= trial.end
    if source not in ("blue_cross_marker", "blue_cross_hybrid"):
        return dict(row, coverage=";".join(notes + ["excluded"]))
    if trial.rates_changed:
        notes.append("fps_changed")
    if trial.peak is not None:
        row["point_peak"] = trial.peak
    if trial.growth is not None and trial.offline is not None and trial.growth <= trial.offline:
        row["last_point_growth_to_offline_ms"] = trial.offline - trial.growth
    if source == "blue_cross_hybrid":
        return dict(row, coverage=";".join(notes + ["no_laser_counter"]))
    if session_start is not None and trial.start < session_start:
        return dict(row, coverage=";".join(notes + ["wrong_session"]))
    ends = [t for t in (trial.end, trial.offline, next_start - 1 if next_start else None) if t is not None]
    if not ends or trial.interrupted:
        return dict(row, coverage=";".join(notes + ["unbounded"]))
    end = min(ends)
    seen = {}
    for t, frame, _ in _within(frames, trial.start, end):
        if frame in seen and seen[frame] != t:
            return dict(row, coverage=";".join(notes + ["frame_id_reset"]))
        seen[frame] = t
    if not seen:
        return dict(row, coverage=";".join(notes + ["no_laser"]))
    times = sorted(seen.values())
    span = times[-1] - times[0]
    row.update(frames=len(times), frame_span_ms=span)
    if len(times) > 1:
        gaps = sorted(b - a for a, b in zip(times, times[1:]))
        row["max_gap_ms"] = gaps[-1]
        for p in (50, 95, 99):
            row[f"p{p}_gap_ms"] = gaps[(p * len(gaps) - 1) // 100]
        row["gaps_ge_50ms"] = sum(g >= 50 for g in gaps)
        if span:
            row["observed_fps"] = f"{(len(times) - 1) * 1000 / span:.3f}"
    if trial.end is not None:
        row["last_to_exit_ms"] = trial.end - times[-1]
    if trial.offline is not None:
        row["last_to_offline_ms"] = trial.offline - times[-1]
    # Markers can lag the corresponding laser rows. Match by frame ID, and
    # never include a row from the next active scan or after the connection ended.
    matched = {}
    repeated = False
    failures = 0
    for t, key, count in _within(tracking, trial.start, end):
        if key < 0:
            failures += 1
        elif key in seen:
            repeated |= key in matched
            matched[key] = max(count, matched.get(key, 0))
    if matched:
        row["marker_peak"] = max(matched.values())
    if matched or failures:
        row["tracking_failures"] = failures
    if len(matched) != len(seen) or repeated:
        notes.append("partial_match" if matched or failures else "no_match")
    return dict(row, coverage=";".join(notes) or "ok")


def parse_trials(wine, laser=(), match=(), *, session_start=None):
    """Process iterables of text lines. Return only relative, numeric and fixed vocabulary fields."""
    trials = _states(wine)
    frames, tracking = _plugin(laser, True), _plugin(match, False)
    return [_summary(i + 1, trial, frames, tracking,
                     trials[i + 1].start if i + 1 < len(trials) else None, session_start)
            for i, trial in enumerate(trials)]


def _lines(path):
    """Read a bounded snapshot of a regular file without consuming an unfinished row."""
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        initial = os.fstat(fd)
        if not stat.S_ISREG(initial.st_mode):
            raise ValueError("not regular")
        left = initial.st_size
        skipping = False
        while left > 0:
            chunk = stream.readline(min(left, 16384))
            if not chunk:
                raise ValueError("truncated")
            left -= len(chunk)
            if chunk.endswith(b"\n"):
                if not skipping:
                    yield chunk.decode("utf-8", errors="replace")
                skipping = False
            else:
                skipping = True
        current = os.lstat(path)
        if (initial.st_dev, initial.st_ino, initial.st_size, initial.st_ctime_ns) != (
                current.st_dev, current.st_ino, current.st_size, current.st_ctime_ns):
            raise ValueError("changed")


def read_trials(wine, laser=None, match=None, *, session=None):
    if session is not None:
        if laser is not None or match is not None or not Path(session).is_dir():
            raise ValueError("invalid session")
        laser = Path(session) / "plugin_identify_reconstruct.log"
        match = Path(session) / "plugin_match.log"
    elif laser is None and match is None:
        return parse_trials(_lines(wine))
    elif laser is None or match is None:
        raise ValueError("missing plugin")
    laser, match = map(Path, (laser, match))
    folder = laser.parent.resolve()
    if folder != match.parent.resolve() or laser == match:
        raise ValueError("mixed plugins")
    floor = None
    if re.fullmatch(r"\d{8}_\d{6}", folder.name):
        when = datetime.strptime(folder.name, "%Y%m%d_%H%M%S")
        floor = _second(when.isoformat(" "))
    def plugin(path):
        if session is not None and not os.path.lexists(path):
            return ()
        return _lines(path)
    return parse_trials(_lines(wine), plugin(laser), plugin(match), session_start=floor)


def write_csv(rows, output, *, cadence=False):
    fields = FIELDS + CADENCE if cadence else FIELDS
    writer = csv.DictWriter(output, fieldnames=fields, lineterminator="\n")
    writer.writeheader()
    for row in rows:
        writer.writerow({key: int(v) if isinstance(v, bool) else v for key, v in row.items() if key in fields})


class _Parser(argparse.ArgumentParser):
    def error(self, message):
        self.exit(2, "Invalid arguments. Use --help.\n")


def main(argv=None):
    cli = _Parser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument("--wine", type=Path, default=Path.home() / "Library/Application Support/BambuScan/Logs/wine.log")
    sources = cli.add_mutually_exclusive_group()
    sources.add_argument("--session", type=Path, help="One plugin log directory")
    sources.add_argument("--laser", type=Path, help="Reconstruction log, used with --match")
    cli.add_argument("--match", type=Path, help="Matching log from the same directory")
    cli.add_argument("--cadence", action="store_true", help="Append inter-frame gap statistics")
    args = cli.parse_args(argv)
    if (args.laser is None) != (args.match is None):
        cli.error("pair")
    try:
        rows = read_trials(args.wine, args.laser, args.match, session=args.session)
    except (OSError, ValueError, OverflowError):
        print("Log input unavailable, changed, malformed or from different sessions.", file=sys.stderr)
        return 2
    write_csv(rows, sys.stdout, cadence=args.cadence)
    return 0 if rows else 1


if __name__ == "__main__":
    raise SystemExit(main())
