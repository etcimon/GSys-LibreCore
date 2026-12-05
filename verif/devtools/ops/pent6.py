import re
from collections import Counter
path='/opt/testharness/runs/hyp8-bootwitness-rvfideep/output/trace_rvfi_hart_00.dasm'
# pair pc -> mem target in window 2.4-2.6M lines; show frequent pairs
pairs=Counter()
ln=0
curpc=0
with open(path,errors='replace') as f:
    for l in f:
        ln+=1
        if ln<2400000: continue
        if ln>2600000: break
        m=re.match(r'core\s+0: 0x([0-9a-f]+)', l)
        if m: curpc=int(m.group(1),16)
        mm=re.search(r'mem 0x(?:00000000)?([0-9a-f]{8})', l)
        if mm and curpc:
            pairs[(curpc, int(mm.group(1),16)&0xfffff000)]+=1
for (pc,page),c in pairs.most_common(10):
    print('pc=%x mem-page=%x count=%d'%(pc,page,c))
