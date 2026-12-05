python3 - <<'PY'
import re
from pathlib import Path
A=Path('/opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2500/output/run-hyp8.log')
B=Path('/opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2-2500/output/run-hyp8.log')
def scan(p):
 out={}
 if not p.is_file(): return out
 for ln in p.open(errors='replace'):
  m=re.search(r'\[cycprog\].*\bcyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)',ln)
  if m: out[int(m.group(1))]=(int(m.group(2)),m.group(3))
 return out
a=scan(A);b=scan(B)
keys=sorted(set(a)&set(b))
mis=[(c,a[c],b[c]) for c in keys if a[c]!=b[c]]
print('overlap points',len(keys),'mismatches',len(mis),'maxcycle',max(keys) if keys else 0)
print('sample matches',[(c,a[c]) for c in keys[::max(1,len(keys)//8)][:8]])
print('first mismatches',mis[:5])
PY
