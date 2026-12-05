import re
data=open('/opt/testharness/runs/hyp8-bootwitness-deep100m/output/run-hyp8.log','rb').read().decode(errors='replace')
samples=[]
for m in re.finditer(r'cyc=(\d+)[^\n]*?last_pc=00000000([0-9a-f]+)', data):
    samples.append((int(m.group(1)), m.group(2)))
print('total samples', len(samples))
for lo,hi in [(35,45),(55,65),(65,76)]:
    pcs=[p for c,p in samples if lo*1e6<=c<hi*1e6]
    scan=[p for p in pcs if p.startswith('80012')]
    print('%d-%dM: n=%d scanfrac=%.2f distinct=%d' % (lo,hi,len(pcs),len(scan)/max(1,len(pcs)),len(set(pcs))))
    print('  top:', sorted(set(pcs))[:8])
