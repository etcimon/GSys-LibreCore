#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Run parallel 150k-cycle st_stream A/B comparison across two built Verilator models.

Usage (via testharness_proxy.py py):
  BASE_TAG=hyp8-earlyb8-lat80 TREAT_TAG=hyp8-ipc4b-mc-lat80 \
    python3 verif/devtools/core-debug/ab_st_stream_compare.py
"""
import concurrent.futures
import os
import re
import subprocess
import time
from pathlib import Path

RUNS = Path(os.environ.get("RUNS_DIR", "/opt/testharness/runs"))


def run_one(item):
    label, bin_path, elf_path, max_cyc = item
    out = Path(os.environ["TH_OUT_DIR"])
    out.mkdir(parents=True, exist_ok=True)
    logf = out / f"st_stream_{label}.log"
    cmd = [
        str(bin_path),
        "+tohost_addr=0x80001000",
        "+debug_disable",
        f"+max-cycles={max_cyc}",
        "+cycle-count",
        "+stall_census",
        "+core_notrace",
        "+rvfi_notrace",
        str(elf_path),
    ]
    t0 = time.time()
    with logf.open("w") as fh:
        p = subprocess.run(cmd, stdout=fh, stderr=subprocess.STDOUT, timeout=1800)
    wall = time.time() - t0
    txt = logf.read_text(errors="replace")
    c0 = re.findall(
        r"\[stall-census\] final cyc=(\d+) hart=0 ret=(\d+) ack_cyc=(\d+) ack_full=(\d+) ipc=([\d.]+) \| ([^\n]+)",
        txt,
    )
    mh = re.findall(r"\*\*\* \[mc_hub\] ([^\n]+)", txt)
    mc = re.findall(r"\*\*\* \[mc_cache\] ([^\n]+)", txt)
    return {
        "label": label,
        "rc": p.returncode,
        "wall_s": round(wall, 1),
        "c0": c0[0] if c0 else None,
        "mc_hub": mh[-1] if mh else None,
        "mc_cache": mc[-1] if mc else None,
    }


def main():
    base_tag = os.environ.get("BASE_TAG", "hyp8-earlyb8-lat80")
    treat_tag = os.environ.get("TREAT_TAG", "hyp8-ipc4b-mc-lat80")
    elf = Path(os.environ.get("ST_STREAM_ELF", "/opt/testharness/runs/run-ipc1-mc-lat80-suite/output/elf/st_stream.elf"))
    max_cyc = int(os.environ.get("MAX_CYCLES", "150000"))
    items = [
        ("baseline", RUNS / base_tag / "output/model/Variane_testharness", elf, max_cyc),
        ("treatment", RUNS / treat_tag / "output/model/Variane_testharness", elf, max_cyc),
    ]
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as ex:
        res = list(ex.map(run_one, items))
    for r in res:
        print(f"=== {r['label']} (wall={r['wall_s']}s) ===", flush=True)
        print("  c0    :", r["c0"], flush=True)
        print("  mc_hub:", r["mc_hub"], flush=True)
        print("  mc_cac:", r["mc_cache"], flush=True)


if __name__ == "__main__":
    main()
