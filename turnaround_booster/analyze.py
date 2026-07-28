#!/usr/bin/env python3
"""
analyze.py — 내부 시험 Baseline statistical analysis.
Usage: python3 analyze.py results/baseline_results.csv
"""
import sys
import csv
import statistics
import json

def load(path: str):
    rows = []
    with open(path, newline="") as f:
        reader = csv.DictReader(f)
        for row in reader:
            rows.append(row)
    return rows

def parse_ms(v: str):
    try:
        return float(v)
    except (ValueError, TypeError):
        return None

PHASE_COLS = [
    ("kubelet_detection_ms",   "② Container exit → kubelet Succeeded"),
    ("scheduling_decision_ms", "⑥ Pod B scheduling decision"),
    ("container_creation_ms",  "⑦ Container creation/start"),
    ("init_to_inference_ms",   "⑧ GPU init + first inference"),
    ("total_turnaround_ms",    "Total turnaround (Pod A infer_end → Pod B infer_start)"),
]

def stats(values):
    if not values:
        return {"n": 0, "mean": None, "median": None, "stdev": None, "min": None, "max": None}
    n = len(values)
    mean = statistics.mean(values)
    median = statistics.median(values)
    stdev = statistics.stdev(values) if n > 1 else 0.0
    return {"n": n, "mean": mean, "median": median, "stdev": stdev, "min": min(values), "max": max(values)}

def fmt(v):
    return f"{v:8.0f}" if v is not None else "     N/A"

def main():
    if len(sys.argv) < 2:
        print(f"Usage: {sys.argv[0]} <baseline_results.csv>")
        sys.exit(1)

    rows = load(sys.argv[1])
    total = len(rows)

    # Split warmup / real
    warmup_rows = [r for r in rows if r.get("warmup", "0") == "1"]
    real_rows   = [r for r in rows if r.get("warmup", "0") == "0"]
    print(f"Loaded {total} rows: {len(warmup_rows)} warmup, {len(real_rows)} real")

    if not real_rows:
        print("No real (non-warmup) rows found.")
        sys.exit(1)

    print()
    hdr = f"{'Stage':<55} {'Mean(ms)':>9} {'Median':>9} {'Stdev':>9} {'Min':>9} {'Max':>9} {'N':>4}"
    print(hdr)
    print("─" * len(hdr))

    results = {}
    for col, label in PHASE_COLS:
        vals = [parse_ms(r[col]) for r in real_rows if parse_ms(r.get(col)) is not None]
        s = stats(vals)
        results[col] = s
        if s["n"] == 0:
            print(f"  {label:<53} {'N/A':>9}")
        else:
            print(
                f"  {label:<53}"
                f" {fmt(s['mean'])}"
                f" {fmt(s['median'])}"
                f" {fmt(s['stdev'])}"
                f" {fmt(s['min'])}"
                f" {fmt(s['max'])}"
                f" {s['n']:>4}"
            )

    print()
    # Dominant bottleneck
    real_phases = [(col, results[col]) for col, _ in PHASE_COLS[:-1] if results[col]["n"] > 0]
    if real_phases:
        dom_col, dom_s = max(real_phases, key=lambda x: x[1]["mean"] or 0)
        dom_label = dict(PHASE_COLS)[dom_col]
        print(f"Dominant bottleneck: {dom_label}  mean={dom_s['mean']:.0f}ms")

    total_s = results.get("total_turnaround_ms", {})
    if total_s.get("mean") is not None:
        print(f"Total turnaround:    mean={total_s['mean']:.0f}ms  ({total_s['mean']/1000:.2f}s)")

    # Warmup comparison
    if warmup_rows and real_rows:
        wup_vals = [parse_ms(r["total_turnaround_ms"]) for r in warmup_rows if parse_ms(r.get("total_turnaround_ms")) is not None]
        real_vals = [parse_ms(r["total_turnaround_ms"]) for r in real_rows if parse_ms(r.get("total_turnaround_ms")) is not None]
        if wup_vals and real_vals:
            print(f"\nWarmup total mean={statistics.mean(wup_vals):.0f}ms  vs  Real mean={statistics.mean(real_vals):.0f}ms")

    # JSON dump for reference
    out_json = sys.argv[1].replace(".csv", "_stats.json")
    with open(out_json, "w") as f:
        json.dump(results, f, indent=2)
    print(f"\nStats JSON: {out_json}")

if __name__ == "__main__":
    main()
