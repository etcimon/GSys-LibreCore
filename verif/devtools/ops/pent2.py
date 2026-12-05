import re
path='/opt/testharness/runs/hyp8-bootwitness-rvfideep/output/trace_rvfi_hart_00.dasm'
# exact tag positions: root BEGIN_NODE at struct+0 (addr 0x8001e000+0? need exact base)
# first: find the actual struct base — the very first accessed addr in range during scan
# simpler: count accesses per exact word address for the busiest words
counts={}
deep=[]
ln=0
with open(path,errors='replace') as f:
    for l in f:
        ln+=1
        if 'mem 0x' not in l: continue
        m=re.search(r'mem 0x(?:00000000)?(8001[0-9a-f]{4})', l)
        if not m: continue
        a=int(m.group(1),16)
        if 0x8001e000<=a<0x8001f800:
            counts[a]=counts.get(a,0)+1
            if a>=0x8001f700: deep.append((ln,a))
# top 12 hottest addresses
top=sorted(counts.items(), key=lambda kv:-kv[1])[:12]
for a,c in top: print('addr=%x off=0x%x count=%d'%(a,a-0x8001e000,c))
print('deep(>=0x1700) access count:', len(deep))
if deep:
    print('first deep at line', deep[0][0], 'of', ln, 'total lines')
    print('last deep at line', deep[-1][0])
