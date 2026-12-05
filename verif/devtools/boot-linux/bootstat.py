import re
data=open('/opt/testharness/runs/hyp8-bootwitness-deep100m/output/run-hyp8.log','rb').read()
out=[m.group(1) for m in re.finditer(rb'\[uart\] (.)', data)]
cycs=re.findall(rb'cycprog[^\n]*cyc=(\d+)', data)
print('cyc', cycs[-1].decode() if cycs else '?', 'uart bytes', len(out))
pcs=re.findall(rb'last_pc=00000000([0-9a-f]+)', data[-300000:])
print('recent distinct pcs:', sorted(set(pcs))[:12])
