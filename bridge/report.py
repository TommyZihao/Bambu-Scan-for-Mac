"""Summarize validated timing samples. Times include the simulated IPC round trip."""
import csv
from math import ceil, isfinite
from pathlib import Path
from statistics import median


def validate(records, cases, column, key, metrics):
    observed = {(r["build"], int(r["run"]), r[column], int(r[key])) for r in records}
    expected = {(build, run, case, n) for run, build in
                enumerate(("original", "fair", "fair", "original"), 1)
                for case, numbers in cases.items() for n in numbers}
    if observed != expected or len(records) != len(expected):
        raise ValueError("Missing or duplicate measurements")
    for row in records:
        if any(not isfinite(float(row[k])) or float(row[k]) <= 0 for k in metrics):
            raise ValueError("Invalid time value")


def summarize(contention, uncontended=None, check_timing=False):
    validate(contention, {"device": range(1, 25, 2), "stream": range(2, 25, 2)},
             "sync", "round", ("query_ms", "burst_ms"))
    print("build     sync       n    p50_ms  p95_ms  max_ms   burst_median_ms")
    for build in ("original", "fair"):
        for kind in ("device", "stream", "all"):
            rows = [r for r in contention if r["build"] == build and
                    (kind == "all" or r["sync"] == kind)]
            times = sorted(float(r["query_ms"]) for r in rows)
            burst = median(float(r["burst_ms"]) for r in rows)
            p95 = times[ceil(0.95*len(times))-1]
            print(f"{build:9} {kind:8} {len(rows):3} {median(times):8.2f} "
                  f"{p95:7.2f} {max(times):7.2f} {burst:11.2f}")
            if check_timing and build == "fair" and p95 > 2.5 * burst / 8:
                raise SystemExit(f"{kind}: fair query p95 exceeds 2.5 sync intervals")
    if uncontended is None:
        return
    groups = {op: range(1, 13) for op in ("init_cached", "device", "stream", "memory")}
    validate(uncontended, groups, "operation", "batch", ("ns_per_call",))
    print("single caller    n_batches/variant   baseline_ns   fair_ns  delta_ns")
    for op in groups:
        values = []
        for build in ("original", "fair"):
            rows = [r for r in uncontended if r["build"] == build and r["operation"] == op]
            if any(int(r["count"]) != (50000 if op == "init_cached" else 500) for r in rows):
                raise ValueError("Wrong batch size")
            values.append(median(float(r["ns_per_call"]) for r in rows))
        a, b = values
        print(f"{op:15} {len(rows):18} {a:13.1f} {b:9.1f} {b-a:9.1f}")


def read_csv(name):
    with Path(__file__).with_name(name).open(newline="") as f:
        return list(csv.DictReader(f))


if __name__ == "__main__":
    print("Release reference")
    summarize(read_csv("benchmark.csv"))
    print("Rebuilt control and PR #26")
    summarize(read_csv("offline-contention.csv"), read_csv("uncontended.csv"))
