#!/usr/bin/env python3
"""
analyze_precision.py — 내부 시험 stage decomposition analysis.
Usage: python3 analyze_precision.py results/exp3/precision_results.csv
"""

import sys
import csv
import statistics

def load_csv(path):
    rows = []
    with open(path) as f:
        reader = csv.DictReader(f)
        for row in reader:
            rows.append(row)
    return rows

def to_float(v):
    try:
        return float(v)
    except (TypeError, ValueError):
        return None

def stats(values):
    vals = [v for v in values if v is not None]
    n = len(vals)
    if n == 0:
        return {"n": 0, "mean": None, "median": None, "std": None, "min": None, "max": None}
    return {
        "n": n,
        "mean": statistics.mean(vals),
        "median": statistics.median(vals),
        "std": statistics.stdev(vals) if n > 1 else 0.0,
        "min": min(vals),
        "max": max(vals),
    }

def fmt(v, decimals=1):
    if v is None:
        return "N/A"
    return f"{v:.{decimals}f}"

def main():
    if len(sys.argv) < 2:
        print("Usage: python3 analyze_precision.py <csv_path>")
        sys.exit(1)

    path = sys.argv[1]
    rows = load_csv(path)
    total = len(rows)

    # Separate warmup vs real
    real = [r for r in rows if r.get("warmup", "1") == "0"]
    warmup = [r for r in rows if r.get("warmup", "1") == "1"]

    print(f"\n{'='*65}")
    print(f"  내부 시험: GPU Resource Release Stage Decomposition")
    print(f"{'='*65}")
    print(f"  Total iterations: {total}  (warmup={len(warmup)}, real={len(real)})\n")

    if not real:
        print("  No real (non-warmup) iterations found.")
        sys.exit(0)

    # Stages: (label, col, desc, reliable)
    # reliable=False → T4/T6 use periodic global events; negatives filtered; flagged with *
    stages = [
        ("T0→T1",  "t0_to_t1_ms",  "Process exit (pgrep 1ms poll)",         True),
        ("T0→Tfin","t_container_finished_ms","Container finishedAt (K8s API)",True),
        ("T0→T2",  "t0_to_t2_ms",  "PLEG: container death (generic.go:184)", True),
        ("T0→T5",  "t0_to_t5_ms",  "Pod status→Succeeded (status_manager)",  True),
        ("T0→T3",  "t0_to_t3_ms",  "SyncTerminatingPod (kubelet.go:1884)",   True),
        ("T0→T4",  "t0_to_t4_ms",  "GPU device update* (manager.go:279)",    False),
        ("T0→T6",  "t0_to_t6_ms",  "syncNodeStatus* (interface.go:432)",     False),
    ]

    # Incremental deltas between stages (reliable only)
    inc_pairs = [
        ("T1→T2", "t0_to_t1_ms", "t0_to_t2_ms", "PLEG detection lag after process exit"),
        ("T2→T5", "t0_to_t2_ms", "t0_to_t5_ms", "Pod status update after PLEG"),
        ("T2→T3", "t0_to_t2_ms", "t0_to_t3_ms", "Sandbox cleanup after PLEG"),
    ]

    # ── Cumulative table ────────────────────────────────────────────────────────
    print(f"  {'Stage':<10} {'n':>4} {'mean(ms)':>10} {'median':>8} {'std':>8} {'min':>8} {'max':>8}  Description")
    print(f"  {'-'*10} {'-'*4} {'-'*10} {'-'*8} {'-'*8} {'-'*8} {'-'*8}  {'-'*42}")

    for label, col, desc, reliable in stages:
        if col == "t_container_finished_ms":
            vals = []
            for r in real:
                t0 = to_float(r.get("t0_ns"))
                tfin = to_float(r.get("t_container_finished_ms"))
                if t0 is not None and tfin is not None:
                    t0_ms_val = t0 / 1e6
                    delta = tfin - t0_ms_val
                    if 0 < delta < 30000:
                        vals.append(delta)
            s = stats(vals)
        elif not reliable:
            # T4/T6: filter negatives (periodic background event contamination)
            vals = [v for v in (to_float(r.get(col)) for r in real)
                    if v is not None and v > 0]
            s = stats(vals)
        else:
            vals = [to_float(r.get(col)) for r in real]
            s = stats(vals)

        flag = "" if reliable else f" ({s['n']}/{len(real)} pos)"
        print(f"  {label:<10} {s['n']:>4} {fmt(s['mean']):>10} {fmt(s['median']):>8} "
              f"{fmt(s['std']):>8} {fmt(s['min']):>8} {fmt(s['max']):>8}  {desc}{flag}")

    # ── Incremental table ───────────────────────────────────────────────────────
    print(f"\n  {'Interval':<10} {'n':>4} {'mean(ms)':>10} {'median':>8} {'std':>8}  Description")
    print(f"  {'-'*10} {'-'*4} {'-'*10} {'-'*8} {'-'*8}  {'-'*30}")

    for label, col_a, col_b, desc in inc_pairs:
        vals = []
        for r in real:
            a = to_float(r.get(col_a))
            b = to_float(r.get(col_b))
            if a is not None and b is not None:
                delta = b - a
                if delta >= 0:
                    vals.append(delta)
        s = stats(vals)
        print(f"  {label:<10} {s['n']:>4} {fmt(s['mean']):>10} {fmt(s['median']):>8} "
              f"{fmt(s['std']):>8}  {desc}")

    # ── Coverage summary ────────────────────────────────────────────────────────
    print(f"\n  {'Stage':<10} {'available':>10} {'missing':>10}")
    print(f"  {'-'*10} {'-'*10} {'-'*10}")
    for label, col, _, *_rest in stages:
        if col == "t_container_finished_ms":
            col_check = "t_container_finished_ms"
            label = "Tfin"
        else:
            col_check = col
        avail = sum(1 for r in real if to_float(r.get(col_check)) is not None)
        missing = len(real) - avail
        print(f"  {label:<10} {avail:>10} {missing:>10}")

    # ── Raw table (first 10 real rows) ─────────────────────────────────────────
    print(f"\n  Raw data (first 10 real iterations):")
    header = ["iter", "t0→t1", "t0→t2", "t0→t3", "t0→t4", "t0→t5", "t0→t6"]
    cols   = ["iteration", "t0_to_t1_ms", "t0_to_t2_ms", "t0_to_t3_ms",
              "t0_to_t4_ms", "t0_to_t5_ms", "t0_to_t6_ms"]
    print("  " + "  ".join(f"{h:>8}" for h in header))
    for r in real[:10]:
        row_vals = [r.get("iteration", "?")] + [
            fmt(to_float(r.get(c))) for c in cols[1:]
        ]
        print("  " + "  ".join(f"{v:>8}" for v in row_vals))

    print(f"\n{'='*65}\n")

if __name__ == "__main__":
    main()
