#!/usr/bin/env python3
# Single-pass extractor: phys-reg lifecycle + mispredict events from a
# witness log region. Reads file once, emits compact event stream.
# Usage: extract_wedge.py <log> <cyc_lo> <cyc_hi> [REG]
import re, sys

path = sys.argv[1]
lo   = int(sys.argv[2]); hi = int(sys.argv[3])
REG  = int(sys.argv[4]) if len(sys.argv) > 4 else 78

cyc_re  = re.compile(r"(?:cycle|cyc|c)=(\d{6,})")
# smt-flow slot/alloc/publish/cancel lines carry a cycle= field
sf_re   = re.compile(r"\[smt-flow\]")
cnc_re  = re.compile(r"\[cnc\]")
hang_re = re.compile(r"\[hang\]")

def cyc_of(ln):
    m = cyc_re.search(ln)
    return int(m.group(1)) if m else -1

out = []
cur_hang_cyc = None
with open(path, errors="replace") as f:
    for ln in f:
        # smt-flow / cnc events: keep if cycle in window
        if sf_re.search(ln) or cnc_re.search(ln):
            c = cyc_of(ln)
            if lo <= c <= hi:
                out.append(ln.rstrip())
            continue
        # hang dumps: track snapshot cycle, keep phys-REG producer/consumer lines
        if hang_re.search(ln):
            c = cyc_of(ln)
            if c > 0:
                cur_hang_cyc = c
            # SBX/IQ/IQd lines referencing REG
            if ("prd=%d" % REG) in ln or ("prs1=%d" % REG) in ln or ("prs2=%d" % REG) in ln:
                out.append("SNAP@%s %s" % (cur_hang_cyc, ln.rstrip()))
            continue

sys.stdout.write("\n".join(out))
sys.stdout.write("\n=== total %d lines ===\n" % len(out))
