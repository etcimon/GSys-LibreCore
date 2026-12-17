#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Aggregate per-case verdicts across Storamic checkpoint suite shards for a given intTag.

Usage (local or on harness):
  INT_TAG=hyp8-mc-ckpt-05 python3 verif/devtools/analysis/aggregate_ckpt_shards.py
"""
import glob
import json
import os

CASES = [
    "boot",
    "flow",
    "oracle-expect-b",
    "presence-drop",
    "power-good-drop",
    "hot-swap",
    "cold-recovery",
    "cold-oracle-expect-b",
    "mh-dual-active",
    "mh-oracle-peer-b",
    "skip-boot-cold",
    "skip-boot-oracle-b",
]


def main():
    int_tag = os.environ.get("INT_TAG", "hyp8-mc-ckpt-05")
    runs_dir = os.environ.get("RUNS_DIR", "/opt/testharness/runs")
    rows = {}
    for j in sorted(glob.glob(f"{runs_dir}/*-suite-*/output/storamic-ckpt-results.json")):
        try:
            d = json.loads(open(j).read())
        except Exception:
            continue
        if d.get("intTag") != int_tag:
            continue
        shard = j.replace("\\", "/").split("/runs/")[1].split("/")[0]
        for name, sim in d.get("cases", {}).items():
            if name == "_elfs":
                continue
            rows.setdefault(name, []).append(
                (shard, sim.get("pass"), sim.get("prog_exit"), sim.get("fail_code"), sim.get("why"), sim.get("success"))
            )
    print("INT_TAG", int_tag)
    allpass = True
    for c in CASES:
        if c not in rows:
            print(f"{c:24s} NOT-RUN")
            allpass = False
            continue
        for shard, p, pe, fc, why, succ in rows[c]:
            mark = "PASS" if p else "FAIL"
            if not p:
                allpass = False
            print(f"{c:24s} {mark:4s} shard={shard:34s} prog_exit={pe} fail={fc} succ={succ} why={why}")
    print("ALL_PASS" if allpass else "INCOMPLETE_OR_FAIL")


if __name__ == "__main__":
    main()
