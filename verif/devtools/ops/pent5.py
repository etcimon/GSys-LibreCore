import re
from collections import Counter
path='/opt/testharness/runs/hyp8-bootwitness-rvfideep/output/trace_rvfi_hart_00.dasm'
mem=Counter()
ln=0
with open(path,errors='replace') as f:
    for l in f:
        ln+=1
        if ln<2400000: continue
        if ln>3000000: break
        m=re.search(r'mem 0x(?:00000000)?([0-9a-f]{8})', l)
        if m:
            a=int(m.group(1),16)
            mem[a&0xfffff000]+=1
print('hot memory pages in zero-scan window:')
for p,c in mem.most_common(10):
    print('  page %x: %d'%(p,c))
