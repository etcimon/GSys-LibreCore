#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Reconstruct memory write beats from [socw] AXI write-trace log lines.

Usage:
  python3 verif/devtools/core-debug/reconstruct_socw_writes.py <run-hyp8.log> [--out /tmp/socw_mem.json]
"""
import argparse
import json
import re
from pathlib import Path

PAT = re.compile(
    r"\[socw\].*?awv=(\d) awr=(\d) awaddr=([0-9a-f]+) awid=([0-9a-f]+) awlen=([0-9a-f]+) "
    r"\| wv=(\d) wr=(\d) wdata=([0-9a-f]+) wlast=(\d) \| bv=(\d) br=(\d)"
)


def parse_writes(path: Path):
    awq = {}
    writes = []
    nlines = 0
    with path.open(errors="replace") as fh:
        for line in fh:
            if not line.startswith("[socw]"):
                continue
            nlines += 1
            m = PAT.search(line)
            if not m:
                continue
            awv, awr, awaddr, awid, awlen, wv, wr, wdata, wlast, _bv, _br = m.groups()
            if awv == "1" and awr == "1":
                awq.setdefault(int(awid, 16), []).append([int(awaddr, 16), int(awlen, 16), 0])
            if wv == "1" and wr == "1":
                tgt = next(((iid, q[0]) for iid, q in awq.items() if q), None)
                if tgt is None:
                    writes.append(("orphan", int(wdata, 16)))
                    continue
                iid, entry = tgt
                beat_addr = entry[0] + entry[2] * 8
                writes.append((beat_addr, int(wdata, 16)))
                entry[2] += 1
                if wlast == "1":
                    awq[iid].pop(0)
    return writes, nlines


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("logfile", type=Path)
    ap.add_argument("--out", type=Path, default=None)
    args = ap.parse_args()

    writes, nl = parse_writes(args.logfile)
    orphans = sum(1 for a, _ in writes if a == "orphan")
    mem = {}
    for addr, data in writes:
        if addr == "orphan":
            continue
        for b in range(8):
            mem[addr + b] = (data >> (8 * b)) & 0xFF
    print(f"socw_lines={nl} beats={len(writes)} orphans={orphans} image_bytes={len(mem)}")
    if args.out is not None:
        args.out.write_text(json.dumps({"socw_lines": nl, "orphans": orphans, "bytes": len(mem)}, indent=2))


if __name__ == "__main__":
    main()
