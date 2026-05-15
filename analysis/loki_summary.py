#!/usr/bin/env python3
"""Read Loki JSONL measurements and emit a summary table identical in
shape to the one used in §5.3 of RESULT.md.

Usage:
  python3 analysis/loki_summary.py results-loki/*.jsonl
"""
import json
import statistics
import sys
from collections import defaultdict
from pathlib import Path


def p95(xs):
    if not xs:
        return None
    xs = sorted(xs)
    k = max(0, min(len(xs) - 1, int(round(0.95 * (len(xs) - 1)))))
    return xs[k]


def main(paths):
    by_key = defaultdict(list)
    factor_keys = defaultdict(lambda: defaultdict(list))
    cold = defaultdict(list)
    for p in paths:
        for line in Path(p).read_text().splitlines():
            if not line.strip():
                continue
            r = json.loads(line)
            sys_, sc = r["system"], r["scenario"]
            factor = r["env"]["factor"]
            ms = r["client_elapsed_ms"]
            if r["run_type"] == "hot":
                by_key[(sys_, sc)].append(ms)
                factor_keys[factor][(sys_, sc)].append(ms)
            else:
                cold[(sys_, sc)].append(ms)

    print("=== Aggregated hot-run latency (ms) ===")
    print(f"{'sys':<8} {'scn':<4} {'n':>4} {'p50':>8} {'p95':>8} {'max':>8}")
    for k in sorted(by_key):
        xs = by_key[k]
        print(f"{k[0]:<8} {k[1]:<4} {len(xs):>4} "
              f"{statistics.median(xs):>8.0f} {p95(xs):>8.0f} {max(xs):>8.0f}")

    print()
    print("=== Cold-vs-hot (median ms) ===")
    print(f"{'sys':<8} {'scn':<4} {'cold p50':>9} {'hot p50':>9} {'ratio':>6}")
    for k in sorted(by_key):
        c = cold.get(k, [])
        h = by_key[k]
        if not c:
            continue
        cm = statistics.median(c)
        hm = statistics.median(h)
        ratio = cm / hm if hm else float("inf")
        print(f"{k[0]:<8} {k[1]:<4} {cm:>9.0f} {hm:>9.0f} {ratio:>6.1f}")

    print()
    print("=== Per-factor hot p50 (ms) ===")
    factors = sorted(factor_keys)
    scns = sorted({k[1] for k in by_key})
    header = f"{'factor':<18} " + "  ".join(f"{s:>6}" for s in scns)
    print(header)
    for f in factors:
        row = []
        for s in scns:
            xs = factor_keys[f].get(("loki", s), [])
            row.append(f"{statistics.median(xs):>6.0f}" if xs else f"{'-':>6}")
        print(f"{f:<18} " + "  ".join(row))


if __name__ == "__main__":
    paths = [p for p in sys.argv[1:] if Path(p).exists()]
    if not paths:
        print("usage: loki_summary.py <jsonl>...", file=sys.stderr)
        sys.exit(2)
    main(paths)
