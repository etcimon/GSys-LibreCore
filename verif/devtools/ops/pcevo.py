import re
d=open('/opt/testharness/runs/hyp8-bootwitness-deep100m/output/run-hyp8.log',errors='replace').read().splitlines()
# find lines carrying pc info
pats=set()
for l in d:
    m=re.match(r'\[([a-z0-9-]+)\]', l)
    if m: pats.add(m.group(1))
print('line kinds:', sorted(pats))
# look for pc histogram lines
pc_lines=[l for l in d if l.startswith('[pc') or 'pc' in l[:12]]
print('pc-line count:', len(pc_lines))
if pc_lines: print('sample:', pc_lines[0][:200])
