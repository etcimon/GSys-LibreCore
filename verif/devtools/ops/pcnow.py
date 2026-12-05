import re
d=open('/opt/testharness/runs/hyp8-bootwitness-deep100m/output/run-hyp8.log','rb').read()
tail=d[-150000:]
pcs=re.findall(rb'last_pc=00000000([0-9a-f]+)', tail)
print('recent pcs:', sorted(set(pcs)))
cycs=re.findall(rb'cycprog[^\n]*cyc=(\d+)', d)
print('cyc', cycs[-1].decode() if cycs else '?')
