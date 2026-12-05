import re
d=open('/opt/testharness/runs/hyp8-bootwitness-xl10b/output/run-hyp8.log',errors='replace').read().splitlines()
cp=[]
for l in d:
    if l.startswith('[cycprog]'):
        m=re.search(r'cyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)', l)
        if m: cp.append((int(m.group(1)), int(m.group(2)), int(m.group(3),16)))
print('samples:', len(cp))
for cyc,ret,pc in cp[-12:]:
    print('cyc=%d ret=%d pc=%x'%(cyc,ret,pc))
u=re.findall(rb'\[uart\] (.)', open('/opt/testharness/runs/hyp8-bootwitness-xl10b/output/run-hyp8.log','rb').read(), re.DOTALL)
print('uart bytes:', len(u))
