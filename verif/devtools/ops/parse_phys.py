#!/usr/bin/env python3
# Parse hyp8-witness-physdbg run-hyp8.log iqdump hd_print dumps to reconstruct
# phys-reg (default 78) alloc->bind->ready->free->realloc lifecycle.
# hd_print lines (g6lc_core.sv):
#   [hang] cyc=N ...            dump header (one per dump)
#   [hang] SBX slot=S pc=P fu=F op=O prd=D hart=H
#   [hang] IQ[i] tid=T fu=F op=O pc=P rs1=r rs2=r rs3=r bypass=b ready=R prs1=A prs2=B
#   [hang] IQd[i] iss=b prd=D pt=.. sp=... ord=.. leg=.. hart=H
import re, sys, collections

path = sys.argv[1] if len(sys.argv) > 1 else 'run-hyp8.log'
PHYS = int(sys.argv[2]) if len(sys.argv) > 2 else 78

re_cyc  = re.compile(r'\[hang\] cyc=(\d+)')
re_sbx  = re.compile(r'\[hang\] SBX slot=(\d+) pc=([0-9a-f]+) fu=(\d+) op=(\d+) prd=(\d+) hart=(\d+)')
re_iq   = re.compile(r'\[hang\] IQ\[(\d+)\] tid=(\d+) fu=(\d+) op=(\d+) pc=([0-9a-f]+) rs1=(\d) rs2=(\d) rs3=(\d) bypass=(\d) ready=([0-9a-fx]+) prs1=(\d+) prs2=(\d+)')
re_iqd  = re.compile(r'\[hang\] IQd\[(\d+)\] iss=(\d) prd=(\d+)')

dumps = []   # list of dicts
cur = None
with open(path, 'r', errors='replace') as f:
    for line in f:
        m = re_cyc.search(line)
        if m:
            cur = {'cyc': int(m.group(1)), 'sbx': [], 'iq': [], 'iqd': []}
            dumps.append(cur)
            continue
        if cur is None:
            continue
        m = re_sbx.search(line)
        if m:
            cur['sbx'].append(dict(slot=int(m.group(1)), pc=int(m.group(2),16),
                fu=int(m.group(3)), op=int(m.group(4)), prd=int(m.group(5)), hart=int(m.group(6))))
            continue
        m = re_iq.search(line)
        if m:
            cur['iq'].append(dict(idx=int(m.group(1)), tid=int(m.group(2)), fu=int(m.group(3)),
                op=int(m.group(4)), pc=int(m.group(5),16), rs1=int(m.group(6)), rs2=int(m.group(7)),
                rs3=int(m.group(8)), bypass=int(m.group(9)), ready=m.group(10),
                prs1=int(m.group(11)), prs2=int(m.group(12))))
            continue
        m = re_iqd.search(line)
        if m:
            cur['iqd'].append(dict(idx=int(m.group(1)), iss=int(m.group(2)), prd=int(m.group(3))))
            continue

print(f"# {len(dumps)} dumps, tracking phys{PHYS}")
for d in dumps:
    cyc = d['cyc']
    # producers of PHYS: SBX prd==PHYS or IQd prd==PHYS
    prod = [s for s in d['sbx'] if s['prd']==PHYS] + \
           [dict(slot=-1,pc=-1,fu=-1,op=-1,prd=PHYS,hart=-1,idx=q['idx']) for q in d['iqd'] if q['prd']==PHYS]
    # consumers: IQ prs1/prs2==PHYS
    cons = [q for q in d['iq'] if q['prs1']==PHYS or q['prs2']==PHYS]
    # ready summary for consumers
    rdy = collections.Counter(q['ready'] for q in cons)
    print(f"cyc={cyc} producers={[(p.get('slot'),hex(p.get('pc',-1)),p.get('fu'),p.get('hart')) for p in prod]}")
    for q in cons:
        which = 'prs1' if q['prs1']==PHYS else 'prs2'
        print(f"    consumer tid={q['tid']} fu={q['fu']} op={q['op']} pc={q['pc']:#x} {which} ready={q['ready']} rs1={q['rs1']}rs2={q['rs2']}rs3={q['rs3']}")
