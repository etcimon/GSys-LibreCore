echo ingest
python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-openwrtinitblj12-800 hyp8-bootwitness-camref-storamicbopt2-2500 2>&1 | tail -12
echo compare_canonical_bopt2
python3 - <<'PY'
import re
from pathlib import Path
pat=re.compile(r'\[cycprog\].*\bcyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)')
def scan(tag):
 d={}
 p=Path('/opt/testharness/runs')/tag/'output/run-hyp8.log'
 if p.is_file():
  for ln in p.open(errors='replace'):
   m=pat.search(ln)
   if m:d[int(m.group(1))]=(int(m.group(2)),m.group(3))
 return d
a=scan('hyp8-bootwitness-camref-canonical2500r');b=scan('hyp8-bootwitness-camref-storamicbopt2-2500')
keys=sorted(set(a)&set(b));mis=[(c,a[c],b[c]) for c in keys if a[c]!=b[c]]
print('overlap',len(keys),'mismatches',len(mis),'maxoverlap',max(keys) if keys else 0)
print('lastmatches',[(c,a[c],b[c]) for c in keys[-5:]])
print('firstmis',mis[:3])
PY
