#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Harvest core-0 stall-census, fe-supply, disp-supply, mc_cache/mc_hub, and stchk
store-throughput slopes across remote /opt/testharness/runs/<tag>/output/*.log.

Usage:
  python3 verif/devtools/analysis/harvest_ipc_census.py [--runs-dir /opt/testharness/runs] [--prefix hyp8-ipc]
"""
import argparse
import glob
import os
import re


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--runs-dir", default="/opt/testharness/runs")
    ap.add_argument(
        "--prefix",
        action="append",
        default=None,
        help="Run tag prefix filter (repeatable; default: watch-, bench-, hyp8-ipc, hyp8-store, hyp8-earlyb)",
    )
    args = ap.parse_args()
    prefixes = tuple(args.prefix or ("watch-", "bench-", "hyp8-ipc", "hyp8-ifp", "hyp8-fdip", "hyp8-store", "hyp8-earlyb", "run-ipc"))

    candidates = sorted(glob.glob(f"{args.runs_dir}/*/output/*.log"))
    for lg in candidates:
        parts = lg.replace("\\", "/").split("/")
        tag = parts[-3] if len(parts) >= 3 else ""
        base = os.path.basename(lg)
        if any(x in base for x in (".gcc.log", "lint-", "build-", "run_hyp8_integration", "watch_bench", "harvest_")):
            continue
        if not tag.startswith(prefixes):
            continue
        sz = os.path.getsize(lg)
        if sz == 0:
            continue
        with open(lg, "rb") as f:
            head = f.read(min(sz, 30000)).decode("utf-8", "replace")
            if sz > 80000:
                f.seek(sz - 80000)
                tail = f.read().decode("utf-8", "replace")
            else:
                f.seek(0)
                tail = f.read().decode("utf-8", "replace")

        c0_sc = re.findall(r"\[stall-census\] [^\n]*gen_core\[0\][^\n]*", tail)
        if not c0_sc:
            c0_sc = re.findall(r"\[stall-census\] (?:final|periodic)[^\n]*", tail)[:4]
        c0_fe = re.findall(r"\[fe-supply\] [^\n]*gen_core\[0\][^\n]*", tail) or re.findall(r"\[fe-supply\] FINAL[^\n]*", tail)
        c0_dp = re.findall(r"\[disp-supply\] [^\n]*gen_core\[0\][^\n]*", tail) or re.findall(r"\[disp-supply\] FINAL[^\n]*", tail)
        mc = re.findall(r"\*\*\* \[mc_cache\] [^\n]+", tail)
        hub = re.findall(r"\*\*\* \[mc_hub\] [^\n]+", tail)
        mshr = re.findall(r"\*\*\* \[mc_l2mshr\] [^\n]+", tail)
        banner = re.findall(r"(?:\*\*\* \[rvfi\]|PASSED|FAILED|SUCCESS|cycle-count|stopped retiring)[^\n]*", tail)

        st_head = re.findall(r"\[stchk\] t=(\d+) .*?addr=([0-9a-fA-F]+)", head)
        st_tail = re.findall(r"\[stchk\] t=(\d+) .*?addr=([0-9a-fA-F]+)", tail)
        slope_str = ""
        if st_head and st_tail:
            t0 = int(st_head[0][0])
            a0 = max(int(a, 16) for t, a in st_head if int(t) == t0)
            t1 = int(st_tail[-1][0])
            a1 = max(int(a, 16) for t, a in st_tail if int(t) == t1)
            if t1 > t0 and a1 > a0:
                n_stores = (a1 - a0) / 8.0
                cyc_per_st = (t1 - t0) / n_stores
                slope_str = (
                    f"stchk_slope: t={t0}->{t1} (+{t1-t0} cyc), addr={a0:#x}->{a1:#x} "
                    f"(+{int(n_stores)} stores) => {cyc_per_st:.2f} cyc/store ({1.0/cyc_per_st:.5f} st/cyc)"
                )

        print(f"\n--- {tag} / {base} ({sz}B) ---")
        for b in banner[-2:]:
            print("  BANNER:", b[:180])
        if slope_str:
            print(" ", slope_str)
        for x in mc[-1:]:
            print(" ", x[:260])
        for x in mshr[-1:]:
            print(" ", x[:160])
        for x in hub[-1:]:
            print(" ", x[:200])
        for x in c0_sc[-2:]:
            print(" ", x[:250])
        for x in c0_fe[-1:]:
            print(" ", x[:220])
        for x in c0_dp[-1:]:
            print(" ", x[:220])


if __name__ == "__main__":
    main()
