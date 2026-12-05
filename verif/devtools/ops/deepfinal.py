import re
d=open('/opt/testharness/runs/hyp8-bootwitness-deep100m/output/run-hyp8.log','rb').read().decode(errors='replace')
# final census
m=re.findall(r'\[stall-census\] final[^\n]*', d)
print('FINAL CENSUS:', m[-1][:200] if m else 'none')
m2=re.findall(r'\[stall-census\] periodic cyc=100000000[^\n]*', d)
for x in m2[:2]: print('CENSUS@100M:', x[:180])
# final pcs
pcs=re.findall(r'last_pc=00000000([0-9a-f]+)', d[-100000:])
print('final pcs:', sorted(set(pcs)))
# retirement
r=re.findall(r'cycprog[^\n]*retired=(\d+)', d)
print('final retired:', r[-1] if r else '?')
