#!/usr/bin/env python3
# Persistent double-producer detector for iqdump snapshots.
# phys regs recycle fast: a prd legitimately frees+reallocs, so a duplicate
# across two ISSUED SBX slots is usually TRANSIENT (old slot's phys freed,
# new slot reuses it while old still shows issued=1). The BUG is a prd that
# stays duplicated across MANY consecutive snapshots (both producers stuck,
# e.g. the printc phys78 wedge). Report prds duplicated in >=PERSIST consecutive
# snapshots, plus the frozen-commit-head signal.
# Usage: python dup_prd2.py <log> [min_cyc] [max_cyc] [persist=3]
import re, sys
from collections import defaultdict

path = sys.argv[1]
lo = int(sys.argv[2]) if len(sys.argv) > 2 else 0
hi = int(sys.argv[3]) if len(sys.argv) > 3 else 10**18
PERSIST = int(sys.argv[4]) if len(sys.argv) > 4 else 3

cyc_re = re.compile(r"\[hang\] cyc=(\d+)")
sbx_re = re.compile(r"\[hang\] SBX slot=(\d+) pc=([0-9a-f]+) fu=(\d+) op=(\d+) prd=(\d+) hart=(\d+)")
head_re= re.compile(r"\[hang\] SB head slot=(\d+) issued=(\d) valid=(\d) .*pc=([0-9a-f]+)")

cur=None; curhead=None
snaps={}   # cyc -> {prd:set(slots)} preserving insertion order via list
order=[]
with open(path, errors="replace") as f:
    for ln in f:
        m=cyc_re.search(ln)
        if m:
            cur=int(m.group(1))
            if cur not in snaps: order.append(cur); snaps[cur]={}
            continue
        m=head_re.search(ln)
        if m and cur is not None:
            snaps[cur]['head']=(int(m.group(1)),m.group(4))
            continue
        m=sbx_re.search(ln)
        if m and cur is not None and lo<=cur<=hi:
            prd=int(m.group(5))
            if prd!=0:
                snaps[cur].setdefault(prd,[]).append((int(m.group(1)),m.group(2)))

# find prds duplicated in each snapshot, then persistence across order
prev_dups=set()
print("cyc | persistent-dup prds (slots) | frozen-head")
for i,cyc in enumerate(order):
    d={p:v for p,v in snaps[cyc].items() if isinstance(v,list) and len(v)>1}
    pers={p:v for p,v in d.items() if p in prev_dups}
    # frozen head: same head slot+pc as previous snapshot
    frozen=''
    if 'head' in snaps[cyc]:
        h=snaps[cyc]['head']
        if i>0 and 'head' in snaps[order[i-1]] and snaps[order[i-1]]['head']==h:
            frozen=f"FROZEN head slot={h[0]} pc={h[1]}"
    if pers or frozen:
        print(f"{cyc} | "+" ".join(f"prd{p}:{[s for s,_ in v]}" for p,v in sorted(pers.items()))+" | "+frozen)
    prev_dups=set(d.keys())
print("=== done ===")
