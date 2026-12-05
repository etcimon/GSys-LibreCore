#!/usr/bin/env python3
# Decode phys-reg <REG> lifecycle from a +disp_trace windowed log.
# Full event vocab: alloc(busy_prs/rs_rdy) busyset wbclr grant take pop iro
# kill(why=...) rdy. Reconstructs alloc->busy->consumers->wb->free->realloc.
# Usage: python trace_phys.py <log> [REG=78] [TID=<tid>]
import re, sys
from collections import defaultdict

path = sys.argv[1]
REG  = int(sys.argv[2]) if len(sys.argv) > 2 else 78
TIDF = int(sys.argv[3]) if len(sys.argv) > 3 else -1

alloc_re = re.compile(r"\[disp\] alloc c=(\d+) p=(\d+) tid=(\d+) bank=(\d+) ent=(\d+) fu=(\d+) rd=(\d+) prs1=(\d+) prs2=(\d+) prd=(\d+) rs1_rdy=(\d) rs2_rdy=(\d) rs3_rdy=(\d) busy_prs1=(\d) busy_prs2=(\d)")
busy_re  = re.compile(r"\[disp\] busyset c=(\d+) prd=(\d+) tid=(\d+)")
wbclr_re = re.compile(r"\[disp\] wbclr c=(\d+) port=(\d+) tid=(\d+) prd=(\d+) cmt=(\d)")
grant_re = re.compile(r"\[disp\] grant c=(\d+) port=(\d+) tid=(\d+) bank=(\d+) ent=(\d+)")
kill_re  = re.compile(r"\[disp\] kill c=(\d+) (?:port=(\d+) tid=(\d+)|bank=(\d+) ent=(\d+) tid=(\d+)) why=(\w+)")
rdy_re   = re.compile(r"\[disp\] rdy c=(\d+) bank=(\d+) ent=(\d+) tid=(\d+) rdy=(\d)")
take_re  = re.compile(r"\[disp\] take c=(\d+) port=(\d+) tid=(\d+)")
pop_re   = re.compile(r"\[disp\] pop c=(\d+) port=(\d+) tid=(\d+)")
iro_re   = re.compile(r"\[disp\] iro c=(\d+) port=(\d+) tid=(\d+) v=(\d) ack=(\d)")
ctrl_re  = re.compile(r"\[smt-flow\] control cycle=(\d+) flush=(\d) .*mispredict=(\d)")
allocf_re= re.compile(r"\[smt-flow\] alloc cycle=(\d+) port=(\d+) id=(\d+).*pc=([0-9a-fx]+).*rd=(\d+)")

def tid_ok(t): return TIDF < 0 or t == TIDF
prods=[]; cons=[]; busy=[]; wb=[]; kills=[]; rdys=[]; grants=[]; takes=[]; iros=[]; ctrls=[]; sf={}
all_allocs=[]  # (c,tid,prd,prs1,prs2,busy1,busy2) for double-alloc scan
with open(path, errors="replace") as f:
    for ln in f:
        m=alloc_re.search(ln)
        if m:
            c,p,tid,bank,ent,fu,rd,prs1,prs2,prd,r1,r2,r3,bp1,bp2 = m.groups()
            c,p,tid,bank,ent,fu,rd,prs1,prs2,prd = map(int,(c,p,tid,bank,ent,fu,rd,prs1,prs2,prd))
            all_allocs.append((c,tid,prd,prs1,prs2,int(bp1),int(bp2)))
            if tid_ok(tid):
                if prd==REG: prods.append((c,tid,fu,rd,prs1,prs2,int(bp1),int(bp2),'PROD'))
                if prs1==REG or prs2==REG: cons.append((c,tid,fu,rd,prs1,prs2,int(bp1),int(bp2),'CONS'))
            continue
        m=busy_re.search(ln)
        if m:
            c,prd,tid=map(int,m.groups())
            if prd==REG and tid_ok(tid): busy.append((c,tid))
            continue
        m=wbclr_re.search(ln)
        if m:
            c,port,tid,prd,cmt=map(int,m.groups())
            if prd==REG and tid_ok(tid): wb.append((c,tid,cmt))
            continue
        m=kill_re.search(ln)
        if m:
            kills.append(m.groups()); continue
        m=rdy_re.search(ln)
        if m:
            rdys.append(tuple(m.groups())); continue
        m=grant_re.search(ln)
        if m: grants.append(tuple(map(int,m.groups()))); continue
        m=take_re.search(ln)
        if m:
            c,p,tid=map(int,m.groups())
            if tid_ok(tid): takes.append((c,p,tid))
            continue
        m=pop_re.search(ln)
        if m:
            c,p,tid=map(int,m.groups())
            if tid_ok(tid): takes.append((c,p,tid))
            continue
        m=iro_re.search(ln)
        if m:
            c,p,tid,v,ack=map(int,m.groups())
            if tid_ok(tid): iros.append((c,p,tid,v,ack))
            continue
        m=ctrl_re.search(ln)
        if m: ctrls.append(m.groups()); continue
        m=allocf_re.search(ln)
        if m:
            cyc,port,sid,pc,rd=m.groups(); sf[int(sid)]=(pc,rd)

print(f"=== phys{REG}: {len(prods)} producers {len(cons)} consumers {len(busy)} busyset {len(wb)} wbclr {len(kills)} kills ===")
print("--- PRODUCERS prd==REG (c,tid,fu,rd,prs1,prs2,busy1,busy2) ---")
for e in prods: print(f"  c={e[0]} tid={e[1]} fu={e[2]} rd={e[3]} prs1={e[4]} prs2={e[5]} busy1={e[6]} busy2={e[7]}")
print("--- CONSUMERS prs==REG ---")
for e in cons: print(f"  c={e[0]} tid={e[1]} fu={e[2]} rd={e[3]} prs1={e[4]} prs2={e[5]} busy1={e[6]} busy2={e[7]}")
print("--- BUSYSET / WBCLR ---")
for c,t in busy: print(f"  busyset c={c} tid={t}")
for c,t,cm in wb: print(f"  wbclr   c={c} tid={t} cmt={cm}")
if len(prods)>=2:
    print("--- REALLOC pairs (prd==REG produced >1x) = FREE+realloc ---")
    for i in range(1,len(prods)):
        print(f"  prod#{i} c={prods[i][0]} tid={prods[i][1]} fu={prods[i][2]} rd={prods[i][3]}   (prev c={prods[i-1][0]} tid={prods[i-1][1]})")
print("--- KILLS (tid or vanish) ---")
for g in kills[:80]: print(f"  {g}")
print("--- CONTROL (flush/mispredict) ---")
for g in ctrls[:40]: print(f"  {g}")

# ---- general double-alloc scan: prds allocated >1x, show alloc cycle/tid seq ----
# A phys legitimately returns to the pool after wbclr OR a squash/commit free;
# the BUG signature is a 2nd alloc while the 1st producer's consumers still
# reference it. We can't see frees directly, so list every multi-alloc prd and
# its alloc cycle/tid sequence for manual wbclr/kill correlation.
print("\n=== DOUBLE-ALLOC SCAN (prd allocated >1x) ===")
by_prd=defaultdict(list)
for c,tid,prd,p1,p2,b1,b2 in all_allocs: by_prd[prd].append((c,tid))
multi={p:v for p,v in by_prd.items() if len(v)>1}
print(f"{len(multi)} phys regs allocated >1x in window")
for p,v in sorted(multi.items(), key=lambda kv:-len(kv[1]))[:40]:
    print(f"  prd={p}: {len(v)} allocs c={[x[0] for x in v]} tids={[x[1] for x in v]}")
