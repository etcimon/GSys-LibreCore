python3 - <<'PY'
import re
from pathlib import Path
out=Path('/opt/testharness/runs/hyp8-storamic-ab-bopt4/output')
pat=re.compile(r'\[cycprog\].*\bcyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)')
def scan(name):
 d={}
 p=out/name
 if p.exists():
  for ln in p.open(errors='replace'):
   m=pat.search(ln)
   if m:d[int(m.group(1))]=(int(m.group(2)),m.group(3))
 return d
a=scan('bopt2.r1.log');b=scan('bopt4.r1.log')
keys=sorted(set(a)&set(b));mis=[(c,a[c],b[c]) for c in keys if a[c]!=b[c]]
print('overlap',len(keys),'mismatch',len(mis),'max_bopt4',max(b) if b else 0)
print('samples',[(c,a[c],b[c]) for c in keys[-5:]])
print('firstmis',mis[:3])
PY
