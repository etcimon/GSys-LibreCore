#!/usr/bin/env python3
# Correlate smt-flow events for the wedge PCs + mispredict sequence.
# Maps pc->tid->(alloc,wb,retire) and lists control/cnc mispredicts.
import re, sys
from collections import defaultdict

path = sys.argv[1]
KEYPCS = {0x80009fd4:"slot17_addi_sp",0x8000a026:"slot55_ld_a5",
          0x80009fe0:"beqz",0x8000a014:"ld_s2_head",0x8000a518:"ret_target"}
alloc_re=re.compile(r"alloc cycle=(\d+) port=(\d+) id=(\d+) .*pc=([0-9a-f]+)")
wb_re   =re.compile(r"wb cycle=(\d+) port=(\d+) id=(\d+) .*pc=([0-9a-f]+).*data=([0-9a-f]+)")
ret_re  =re.compile(r"retire cycle=(\d+) port=(\d+) id=(\d+) .*pc=([0-9a-f]+)")
ctl_re  =re.compile(r"control cycle=(\d+) .*mispredict=(\d) target=([0-9a-f]+)")
cnc_re  =re.compile(r"\[cnc\] c=(\d+).*bmiss=(\d).*brmisp=(\d).*brtid=(\d+)")
pc_re   =re.compile(r"pc=([0-9a-f]{16})")

tid_pc={}; tid_alloc={}; tid_wb=[]; tid_ret=[]
ctls=[]; cncs=[]
with open(path,errors="replace") as f:
    for ln in f:
        m=alloc_re.search(ln)
        if m:
            c,p,tid,pc=int(m.group(1)),int(m.group(2)),int(m.group(3)),int(m.group(4),16)
            tid_pc[tid]=pc; tid_alloc[tid]=(c,p,pc)
            continue
        m=wb_re.search(ln)
        if m:
            c,p,tid,pc,data=int(m.group(1)),int(m.group(2)),int(m.group(3)),int(m.group(4),16),m.group(5)
            tid_wb.append((c,tid,pc,data)); continue
        m=ret_re.search(ln)
        if m:
            c,p,tid,pc=int(m.group(1)),int(m.group(2)),int(m.group(3)),int(m.group(4),16)
            tid_ret.append((c,tid,pc)); continue
        m=ctl_re.search(ln)
        if m:
            ctls.append((int(m.group(1)),int(m.group(2)),m.group(3))); continue
        m=cnc_re.search(ln)
        if m:
            cncs.append(tuple(int(m.group(i)) for i in range(1,5))); continue

print("=== tids for key PCs ===")
for tid,(c,p,pc) in sorted(tid_alloc.items(), key=lambda x:x[1][0]):
    if pc in KEYPCS:
        nm=KEYPCS[pc]
        wbs=[w for w in tid_wb if w[1]==tid]
        rets=[r for r in tid_ret if r[1]==tid]
        print(f"tid={tid} {nm} pc={pc:#x} alloc_c={c} port={p} wb={len(wbs)} ret={len(rets)}")
        for w in wbs: print(f"    wb c={w[0]} data={w[3]}")
        for r in rets: print(f"    ret c={r[0]}")

print("\n=== control mispredict=1 events ===")
for c,mp,tgt in ctls:
    if mp: print(f"c={c} mispredict target={tgt}")

print("\n=== cnc bmiss/brmisp events (last 30) ===")
for c,bm,br,bt in cncs[-30:]:
    if bm or br: print(f"c={c} bmiss={bm} brmisp={br} brtid={bt}")
