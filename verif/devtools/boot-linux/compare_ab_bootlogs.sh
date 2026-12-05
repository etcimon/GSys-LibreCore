python3 - <<'PY'
from pathlib import Path
import hashlib
out=Path('/opt/testharness/runs/hyp8-storamic-ab-bopt4/output')
for name in ('bopt2.r1.log','bopt4.r1.log'):
 p=out/name
 b=p.read_bytes() if p.exists() else b''
 print(name,'bytes',len(b),'sha256',hashlib.sha256(b).hexdigest(),'lines',b.count(b'\n'))
 if p.exists():
  lines=p.read_text(errors='replace').splitlines()
  print(' last',lines[-3:])
a=(out/'bopt2.r1.log').read_text(errors='replace').splitlines() if (out/'bopt2.r1.log').exists() else []
b=(out/'bopt4.r1.log').read_text(errors='replace').splitlines() if (out/'bopt4.r1.log').exists() else []
n=min(len(a),len(b)); first=next((i for i in range(n) if a[i]!=b[i]),None)
print('common_lines',n,'first_diff',first,'a_len',len(a),'b_len',len(b))
if first is not None: print('A',a[first]); print('B',b[first])
PY
