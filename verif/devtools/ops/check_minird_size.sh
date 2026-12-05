ls -l /opt/testharness/smt2pkg/minird-work/minird.cpio /opt/testharness/smt2pkg/minird-work/minird.cpio.gz 2>/dev/null
python3 - <<'PY'
from pathlib import Path
p=Path('/opt/testharness/smt2pkg/minird-work/minird.cpio')
if p.exists():
 b=p.read_bytes();pos=0;n=0;tot=0
 while pos+110<len(b):
  h=b[pos:pos+110]
  if h[:6]!=b'070701':break
  v=[int(h[6+i*8:14+i*8],16) for i in range(13)]
  body=v[6];nl=v[11];name=b[pos+110:pos+110+nl-1].decode(errors='replace')
  if body:print(name,body,'data_mod8',(pos+110+((nl+1)&~3)+2)%8)
  tot+=body;n+=1;pos=(pos+110+nl+3)&~3;pos=(pos+body+3)&~3
  if name=='TRAILER!!!':break
 print('entries',n,'bodybytes',tot,'len',len(b))
PY
