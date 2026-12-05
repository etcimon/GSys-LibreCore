#!/usr/bin/env python3
# Extract phys-reg <REG> references from iqdump/hd_print ([hang] SBX/IQ/IQd)
# snapshot blocks in a witness log. Shows producers (prd), consumers (prs),
# and ready state across snapshots -> brackets the premature-free/realloc.
# Usage: python iqdump_phys.py <log> [REG=78]
import re, sys
path = sys.argv[1]
REG = int(sys.argv[2]) if len(sys.argv) > 2 else 78

# tag each snapshot by nearest preceding cyc= marker
cyc_re  = re.compile(r"cyc=(\d+)")
sbx_re  = re.compile(r"\[hang\] SBX slot=(\d+) pc=([0-9a-f]+) fu=(\d+) op=(\d+) prd=(\d+) hart=(\d+)")
iq_re   = re.compile(r"\[hang\] IQ\[(\d+)\] tid=(\d+) fu=(\d+) op=(\d+) pc=([0-9a-f]+) rs1=(\d) rs2=(\d) rs3=(\d) bypass=(\d) ready=(\d) prs1=(\d+) prs2=(\d+)")
iqd_re  = re.compile(r"\[hang\] IQd\[(\d+)\] iss=(\d) prd=(\d+) pt=(\d+),(\d+) sp=(\d)(\d)(\d) ord=(\d) leg=(\d) hart=(\d+)")

cur_cyc = "?"
hits = []   # (cyc, kind, detail)
with open(path, errors="replace") as f:
    for ln in f:
        m = cyc_re.search(ln)
        if m: cur_cyc = m.group(1)
        m = sbx_re.search(ln)
        if m and int(m.group(5)) == REG:
            hits.append((cur_cyc, "SBX-producer", f"slot={m.group(1)} pc={m.group(2)} fu={m.group(3)} op={m.group(4)} hart={m.group(6)}"))
            continue
        m = iq_re.search(ln)
        if m:
            prs1, prs2 = int(m.group(11)), int(m.group(12))
            if prs1 == REG or prs2 == REG:
                hits.append((cur_cyc, "IQ-consumer", f"e={m.group(1)} tid={m.group(2)} pc={m.group(5)} prs1={prs1} prs2={prs2} ready={m.group(10)} rs1={m.group(6)} rs2={m.group(7)} rs3={m.group(8)}"))
            continue
        m = iqd_re.search(ln)
        if m and int(m.group(3)) == REG:
            hits.append((cur_cyc, "IQd-dest", f"e={m.group(1)} iss={m.group(2)} prd={m.group(3)} pt={m.group(4)},{m.group(5)} hart={m.group(11)}"))

print(f"=== phys{REG} refs in iqdump snapshots ({len(hits)}) ===")
last_cyc = None
for cyc, kind, det in hits:
    if cyc != last_cyc:
        print(f"\n--- snapshot cyc={cyc} ---")
        last_cyc = cyc
    print(f"  [{kind}] {det}")
