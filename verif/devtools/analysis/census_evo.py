import re
d=open('/opt/testharness/runs/hyp8-bootwitness-xl10b/output/run-hyp8.log',errors='replace').read().splitlines()
# census lines: find pc-sample census blocks; format unknown - look for lines with 'pc' histogram entries
# First inspect what census data exists
kinds={}
for l in d:
    if 'census' in l or 'pc=' in l or 'histogram' in l:
        kinds[l[:60]]=kinds.get(l[:60],0)+1
for k in list(kinds)[:8]:
    print(repr(k), kinds[k])
print('total lines', len(d))
# show a sample of non-uart non-cyc lines
shown=0
for l in d:
    if '[uart]' not in l and 'cyc=' not in l and l.strip() and shown<8:
        print('SAMPLE:', l[:130]); shown+=1
