#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Run an AMOCAS (.W/.D/.Q) ELF under +smt_flow_trace and filter CAS/AMO/register
pair flow events for root-cause inspection.

Usage:
  python3 verif/devtools/core-debug/probe_amocas_flow.py --run-tag <tag> [--elf hyp8_amocas.elf] [--max-cycles 5000]
"""
import argparse
import subprocess
from pathlib import Path


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--runs-dir", default="/opt/testharness/runs")
    ap.add_argument("--run-tag", required=True)
    ap.add_argument("--elf", default="hyp8_amocas.elf")
    ap.add_argument("--tohost", default="0x80001000")
    ap.add_argument("--max-cycles", type=int, default=5000)
    args = ap.parse_args()

    out = Path(args.runs_dir) / args.run_tag / "output"
    model = out / "model" / "Variane_testharness"
    elf = Path(args.elf) if Path(args.elf).is_file() else (out / "inputs" / args.elf)
    cmd = [
        str(model),
        f"+tohost_addr={args.tohost}",
        "+debug_disable",
        f"+max-cycles={args.max_cycles}",
        "+smt_flow_trace",
        "+rvfi_notrace",
        "+core_notrace",
        str(elf),
    ]
    res = subprocess.run(cmd, capture_output=True, text=True)
    keys = ("cas", "CAS", "amo", "AMO", "dual_we", "wt_cas")
    for line in res.stdout.splitlines():
        if any(k in line for k in keys):
            print(line)
    print("--- TAIL ---")
    print("\n".join(res.stdout.splitlines()[-35:]))


if __name__ == "__main__":
    main()
