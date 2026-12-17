#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Compare two mc-directed-results.json or ipc_suite_results.json files.

Usage:
  python3 verif/devtools/analysis/ab_compare_mc_results.py <baseline.json> <treatment.json>
"""
import collections
import json
import sys
from pathlib import Path


def load_entries(path: Path) -> dict:
    raw = json.loads(path.read_text())
    if "tests" in raw and isinstance(raw["tests"], dict):
        return raw["tests"]
    if "benchmarks" in raw and isinstance(raw["benchmarks"], list):
        return {
            b["name"]: {
                "state": "pass" if b.get("pass") else "fail",
                "cycles": b.get("cyc") or b.get("banner_cyc"),
                "ipc": b.get("ipc"),
            }
            for b in raw["benchmarks"]
        }
    raise ValueError(f"Unsupported result schema in {path}")


def main():
    if len(sys.argv) < 3:
        raise SystemExit(f"Usage: {sys.argv[0]} <baseline.json> <treatment.json>")
    base = load_entries(Path(sys.argv[1]))
    treat = load_entries(Path(sys.argv[2]))
    names = sorted(set(base) & set(treat))
    rows, mism = [], []
    for n in names:
        b, t = base[n], treat[n]
        bs, ts = b.get("state"), t.get("state")
        bc, tc = b.get("cycles"), t.get("cycles")
        if bs != ts:
            mism.append((n, bs, ts))
        if bc and tc:
            d = tc - bc
            pct = (d / bc * 100.0) if bc else 0.0
            rows.append((n, bc, tc, d, pct, b.get("ipc"), t.get("ipc")))

    print(f"{'test':<28}{'base_cyc':>12}{'treat_cyc':>12}{'delta':>10}{'pct':>9}{'base_ipc':>10}{'treat_ipc':>11}")
    print("-" * 92)
    for n, bc, tc, d, pct, bi, ti in rows:
        flag = " <<<" if pct < -0.5 else (" +++" if pct > 0.5 else "")
        bis = f"{bi:.4f}" if bi is not None else "-"
        tis = f"{ti:.4f}" if ti is not None else "-"
        print(f"{n:<28}{bc:>12}{tc:>12}{d:>+10}{pct:>+8.2f}%{bis:>10}{tis:>11}{flag}")
    print("-" * 92)
    if rows:
        tot_b = sum(r[1] for r in rows)
        tot_t = sum(r[2] for r in rows)
        print(f"{'TOTAL(cycles)':<28}{tot_b:>12}{tot_t:>12}{tot_t-tot_b:>+10}{(tot_t-tot_b)/tot_b*100:>+8.2f}%")
    print(f"\n=== state mismatches ({len(mism)}) ===")
    for n, bs, ts in mism:
        print(f"  {n}: base={bs} treat={ts}")
    if not mism:
        print("  none")
    print("=== state census ===")
    print("  base :", dict(collections.Counter(x.get("state") for x in base.values())))
    print("  treat:", dict(collections.Counter(x.get("state") for x in treat.values())))


if __name__ == "__main__":
    main()
