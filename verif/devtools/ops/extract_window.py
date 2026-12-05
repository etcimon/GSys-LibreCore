#!/usr/bin/env python3
# Focused: all [disp] events in a cycle window + phys-REG events wider.
import re, sys
path=sys.argv[1]; lo=int(sys.argv[2]); hi=int(sys.argv[3]); REG=int(sys.argv[4]) if len(sys.argv)>4 else 78
cyc=re.compile(r"c=(\d{7,8})")
def C(ln):
    m=cyc.search(ln); return int(m.group(1)) if m else -1
out=[]
with open(path,errors="replace") as f:
    for ln in f:
        if "[disp]" not in ln and "smt-flow. control" not in ln and "[cnc]" not in ln: continue
        c=C(ln)
        # keep: any event in tight window, OR phys-REG event in wide window
        tight = (lo<=c<=hi)
        wide  = (lo-3000<=c<=hi+3000) and ("prd=%d"%REG in ln or "prs1=%d"%REG in ln or "prs2=%d"%REG in ln)
        ctl   = ("control" in ln or "[cnc]" in ln) and (lo-2000<=c<=hi+2000)
        if tight or wide or ctl:
            out.append(ln.rstrip())
sys.stdout.write("\n".join(out)); sys.stdout.write("\n=== %d ===\n"%len(out))
