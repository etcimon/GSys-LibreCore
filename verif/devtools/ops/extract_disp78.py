#!/usr/bin/env python3
# Extract phys-REG lifecycle + wedge-region control from a +disp_trace log.
# One pass; emits compact event stream for REG and the tail window.
import re, sys
path = sys.argv[1]
REG  = int(sys.argv[2]) if len(sys.argv) > 2 else 78
TAIL = int(sys.argv[3]) if len(sys.argv) > 3 else 400   # last N matching-window lines

alloc_re = re.compile(r"\[disp\] alloc c=(\d+) p=(\d+) tid=(\d+) bank=(\d+) ent=(\d+) fu=(\d+) rd=(\d+) prs1=(\d+) prs2=(\d+) prd=(\d+) rs1_rdy=(\d) rs2_rdy=(\d) rs3_rdy=(\d) busy_prs1=(\d) busy_prs2=(\d)")
busy_re  = re.compile(r"\[disp\] busyset c=(\d+) prd=(\d+) tid=(\d+)")
wbclr_re = re.compile(r"\[disp\] wbclr c=(\d+) port=(\d+) tid=(\d+) prd=(\d+) cmt=(\d)")
kill_re  = re.compile(r"\[disp\] kill c=(\d+) (?:port=(\d+) tid=(\d+)|bank=(\d+) ent=(\d+) tid=(\d+)) why=(\w+)")
rdy_re   = re.compile(r"\[disp\] rdy c=(\d+) bank=(\d+) ent=(\d+) tid=(\d+) rdy=(\d)")
grant_re = re.compile(r"\[disp\] grant c=(\d+) port=(\d+) tid=(\d+) bank=(\d+) ent=(\d+)")
take_re  = re.compile(r"\[disp\] take c=(\d+) port=(\d+) tid=(\d+)")
pop_re   = re.compile(r"\[disp\] pop c=(\d+) port=(\d+) tid=(\d+)")
iro_re   = re.compile(r"\[disp\] iro c=(\d+) port=(\d+) tid=(\d+) v=(\d) ack=(\d)")
ctl_re   = re.compile(r"(?:smt-flow. control|cnc) cycle=(\d+)|\[cnc\] c=(\d+)")
anycyc   = re.compile(r"c=(\d{7,8})|cycle=(\d{7,8})")

events=[]   # (c, kind, text)
maxc=0
with open(path, errors="replace") as f:
    for ln in f:
        m=anycyc.search(ln)
        if m:
            cc=int(m.group(1) or m.group(2));
            if cc>maxc: maxc=cc
        hit=False; kind=""
        if "prd=%d"%REG in ln or "prs1=%d"%REG in ln or "prs2=%d"%REG in ln:
            hit=True
        if "[disp]" in ln or "smt-flow. control" in ln or "[cnc]" in ln:
            # keep all disp events in the last window too? -> keep only REG hits + control/cnc
            pass
        if hit:
            events.append(ln.rstrip())

# Also capture control/mispredict + kill events near max cycle
ctrl=[]
with open(path, errors="replace") as f:
    for ln in f:
        if "smt-flow. control" in ln or "[cnc]" in ln or ("[disp] kill" in ln):
            ctrl.append(ln.rstrip())

print("=== max cycle seen:", maxc, "===")
print("=== phys%d events (%d) ===" % (REG, len(events)))
for e in events[-400:]:
    print(e)
print("=== control/cnc/kill tail (%d) ===" % len(ctrl))
for e in ctrl[-200:]:
    print(e)
