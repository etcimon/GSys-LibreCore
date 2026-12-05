import re
d=open('/opt/testharness/runs/hyp8-bootwitness-deep100m/output/run-hyp8.log',errors='replace').read().splitlines()
cp=[]
for l in d:
    if l.startswith('[cycprog]'):
        m=re.search(r'cyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)', l)
        if m: cp.append((int(m.group(1)), int(m.group(2)), int(m.group(3),16)))
# downsample: every 10th sample + classify pcs into scan-region vs other
def cls(pc):
    if 0x80010000<=pc<0x80020000: return 'scan'  # scan/fdt region
    if 0x80200000<=pc: return 'PAYLOAD!'
    return 'other'
prev=None
changes=[]
for cyc,ret,pc in cp:
    c=cls(pc)
    if c!=prev:
        changes.append((cyc,ret,hex(pc),c))
        prev=c
print('region transitions:', len(changes))
for c in changes[:20]: print(c)
print('--- pc samples every 25th:')
for i in range(0,len(cp),25):
    cyc,ret,pc=cp[i]
    print('cyc=%d ret=%d pc=%x'%(cyc,ret,pc))
