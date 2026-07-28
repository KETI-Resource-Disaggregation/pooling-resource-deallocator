#!/usr/bin/env python3
"""
analyze_pipeline.py — 내부 시험 GPU resource release pipeline analysis.
Usage: python3 analyze_pipeline.py results/exp2/release_results.csv
"""
import sys
import csv
import statistics
import json
import os

def load(path):
    rows = []
    with open(path, newline="") as f:
        reader = csv.DictReader(f)
        for row in reader:
            rows.append(row)
    return rows

def parse_f(v):
    try:
        return float(v)
    except (ValueError, TypeError):
        return None

def stats(values):
    if not values:
        return {"n": 0, "mean": None, "median": None, "stdev": None, "min": None, "max": None}
    n = len(values)
    mean = statistics.mean(values)
    median = statistics.median(values)
    stdev = statistics.stdev(values) if n > 1 else 0.0
    return {"n": n, "mean": mean, "median": median, "stdev": stdev, "min": min(values), "max": max(values)}

def fmt(v, w=9):
    if v is None: return f"{'N/A':>{w}}"
    return f"{v:{w}.1f}"

PHASES = [
    ("t0_to_t1_ms",                    "T0→T1   Inference done → process exit (Python cleanup)"),
    ("t0_to_container_finished_ms",    "T0→Tfin  Inference done → kubelet recorded termination"),
    ("t0_to_pod_succeeded_ms",         "T0→Tsucc Inference done → pod phase=Succeeded (K8s API)"),
    ("t_container_finished_to_t6_ms",  "Tfin→T6  kubelet terminated → node MODIFIED (API server)"),
    ("t0_to_t6_ms",                    "T0→T6   Total: inference done → node API updated"),
]

NOTES = {
    "t0_to_t1_ms":
        "  Source: pod stdout ns timestamps. Measures Python torch/cuda cleanup overhead.",
    "t0_to_container_finished_ms":
        "  Source: T0 (pod stdout ns) vs containerStatuses.terminated.finishedAt (K8s API, 1s precision).",
    "t0_to_pod_succeeded_ms":
        "  Source: T0 (pod stdout ns) vs conditions[Ready].lastTransitionTime (K8s API, 1s precision).",
    "t_container_finished_to_t6_ms":
        "  Source: containerStatuses.finishedAt vs first node MODIFIED event from kubectl watch (ms precision).",
    "t0_to_t6_ms":
        "  Key metric. T0 from pod stdout (ns), T6 from node watch stream (ms).",
}

def main():
    if len(sys.argv) < 2:
        print(f"Usage: {sys.argv[0]} <release_results.csv>")
        sys.exit(1)

    rows = load(sys.argv[1])
    warmup = [r for r in rows if r.get("warmup") == "1"]
    real   = [r for r in rows if r.get("warmup") == "0"]
    print(f"Loaded {len(rows)} rows: {len(warmup)} warmup, {len(real)} real\n")
    if not real:
        print("No real rows — nothing to analyse."); sys.exit(1)

    hdr = f"  {'Stage':<55} {'Mean':>9} {'Median':>9} {'Stdev':>9} {'Min':>9} {'Max':>9}  N"
    print(hdr)
    print("  " + "─" * (len(hdr) - 2))

    results = {}
    for col, label in PHASES:
        vals = [parse_f(r.get(col)) for r in real if parse_f(r.get(col)) is not None and parse_f(r.get(col)) >= 0]
        s = stats(vals)
        results[col] = s
        if s["n"] == 0:
            print(f"  {label:<55} {'N/A':>9}  (0/{len(real)} rows)")
        else:
            print(
                f"  {label:<55}"
                f"{fmt(s['mean'])}{fmt(s['median'])}{fmt(s['stdev'])}{fmt(s['min'])}{fmt(s['max'])}"
                f"  {s['n']}"
            )
        if col in NOTES:
            print(NOTES[col])

    print()

    # --- Stage availability summary ---
    print("Availability:")
    for col, label in PHASES:
        n_avail = sum(1 for r in real if parse_f(r.get(col)) is not None and parse_f(r.get(col)) >= 0)
        src = "K8s API (1s precision)" if "container_finished" in col or "pod_succeeded" in col else \
              "pod stdout (ns precision)" if "t0_to_t1" in col else \
              "node watch (ms precision)"
        print(f"  {col:<45} {n_avail}/{len(real)} rows  [{src}]")

    print()

    # --- Dominant bottleneck ---
    total_s = results.get("t0_to_t6_ms", {})
    if total_s.get("mean") is not None:
        print(f"Total T0→T6: mean={total_s['mean']:.1f}ms  ({total_s['mean']/1000:.2f}s)")

    # --- N/A analysis ---
    na_cols = [col for col, _ in PHASES if results.get(col, {}).get("n", 0) == 0]
    if na_cols:
        print("\nN/A stages (require higher edgecore verbosity or different log source):")
        for col in na_cols:
            print(f"  {col}")
        print("  → Need: edgecore --v=4, NVIDIA/KETI device plugin logs, or SSH access")

    # --- JSON export ---
    out_json = sys.argv[1].replace(".csv", "_stats.json")
    with open(out_json, "w") as f:
        json.dump(results, f, indent=2, default=str)
    print(f"\nStats JSON: {out_json}")

if __name__ == "__main__":
    main()
