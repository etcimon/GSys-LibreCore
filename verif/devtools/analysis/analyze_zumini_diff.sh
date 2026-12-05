python3 - <<'PY'
from pathlib import Path
import hashlib
base=Path('/opt/testharness/smt2pkg/Image-openwrt-nohvc-zrone').read_bytes()
for name in ['zmini','zumini','zumini-e']:
 p=Path('/opt/testharness/smt2pkg/Image-openwrt-nohvc-'+name)
 if not p.exists():continue
 b=p.read_bytes(); dif=[i for i,(x,y) in enumerate(zip(base,b)) if x!=y]
 print(name,'len',len(b),'ndif',len(dif),'first',dif[:10],'last',dif[-10:] if dif else [])
 # ranges
 ranges=[]
 for i in dif:
  if not ranges or i>ranges[-1][1]+1:ranges.append([i,i])
  else:ranges[-1][1]=i
 print('ranges',[(hex(a),hex(z),z-a+1) for a,z in ranges[:20]],'nr',len(ranges))
 print('sha',hashlib.sha256(b).hexdigest())
PY
