import re
from collections import Counter
path='/opt/testharness/runs/hyp8-bootwitness-rvfideep/output/trace_rvfi_hart_00.dasm'
# pc histogram for lines 2.4M-3.0M (the zero-scan window)
pcs=Counter()
ln=0
with open(path,errors='replace') as f:
    for l in f:
        ln+=1
        if ln<2400000: continue
        if ln>3000000: break
        m=re.match(r'core\s+0: 0x([0-9a-f]+)', l)
        if m: pcs[int(m.group(1),16)&0xffffff00]+=1
print('hot pc pages in zero-scan window:')
for p,c in pcs.most_common(8):
    print('  page %x: %d'%(p,c))
