import re
d=open('/opt/testharness/runs/hyp8-bootwitness-deep100m/output/run-hyp8.log','rb').read().decode(errors='replace')
# get full periodic census at 100M and final
m=re.findall(r'\[stall-census\] periodic cyc=(?:100000000|99500000)[^\n]*', d)
for x in m[:2]: print(x[:400]); print()
m2=re.findall(r'\[stall-census\] final[^\n]*', d)
for x in m2[:2]: print('FINAL:', x[:400]); print()
m3=re.findall(r'\[fe-supply\] FINAL[^\n]*|\[disp-supply\] FINAL[^\n]*', d)
for x in m3[:2]: print('SUPPLY:', x[:330])
