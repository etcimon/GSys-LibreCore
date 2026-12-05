#!/usr/bin/env python3
# Generic double-producer detector for iqdump/hd_print snapshots.
# For each [hang] cyc=N snapshot, collect all SBX slot prd values; flag any
# prd produced by >=2 DISTINCT issued slots in the SAME snapshot = the
# phys-reg double-allocation bug signature. Also report per-snapshot prd->slots.
# Usage: python dup_prd.py <log> [min_cyc] [max_cyc]
import re, sys
from collections import defaultdict

path = sys.argv[1]
lo = int(sys.argv[2]) if len(sys.argv) > 2 else 0
hi = int(sys.argv[2+1]) if len(sys.argv) > 3 else 10**18

cyc_re = re.compile(r"\[hang\] cyc=(\d+)")
sbx_re = re.compile(r"\[hang\] SBX slot=(\d+) pc=([0-9a-f]+) fu=(\d+) op=(\d+) prd=(\d+) hart=(\d+)")

cur = None
snap = defaultdict(list)   # cyc -> list of (slot,pc,prd,hart)
order = []
with open(path, errors="replace") as f:
    for ln in f:
        m = cyc_re.search(ln)
        if m:
            cur = int(m.group(1)); order.append(cur); continue
        m = sbx_re.search(ln)
        if m and cur is not None and lo <= cur <= hi:
            prd = int(m.group(5))
            if prd != 0:   # prd=0 is the x0/no-dest convention, not an allocation
                snap[cur].append((int(m.group(1)), m.group(2), prd, int(m.group(6))))

bad = 0
for cyc in order:
    if cyc not in snap: continue
    by_prd = defaultdict(list)
    for slot, pc, prd, hart in snap[cyc]:
        by_prd[prd].append((slot, pc, hart))
    dups = {p: v for p, v in by_prd.items() if len(v) > 1}
    if dups:
        bad += 1
        print(f"!!! cyc={cyc} DOUBLE-PRODUCER:")
        for p, v in sorted(dups.items()):
            for slot, pc, hart in v:
                print(f"      prd={p} slot={slot} pc={pc} hart={hart}")
print(f"=== {len(snap)} snapshots scanned, {bad} with duplicate prd ===")
