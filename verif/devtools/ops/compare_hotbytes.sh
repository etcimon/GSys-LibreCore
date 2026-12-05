python3 - <<'PY'
from pathlib import Path
fw=Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf').read_bytes()[0x27000:]
imgs=[Path('/opt/testharness/smt2pkg/Image-openwrt-patched'),Path('/opt/testharness/smt2pkg/Image-openwrt-norand'),Path('/opt/testharness/smt2pkg/Image-openwrt-nohvc-patched'),Path('/opt/testharness/smt2pkg/Image-openwrt-nohvc-zempty')]
for off in [0x27f680,0x287f40,0x3c380,0x657680,0x657f00,0x1c0000,0x500000]:
 print('OFF',hex(off))
 for p in imgs:
  if not p.exists():continue
  b=p.read_bytes(); n=256
  a=fw[off:off+n];c=b[off:off+n]
  same=sum(x==y for x,y in zip(a,c)); pref=next((i for i,(x,y) in enumerate(zip(a,c)) if x!=y),n)
  print(' ',p.name,'same',same,'/',n,'pref',pref,'fw',a[:16].hex(),'img',c[:16].hex())
PY
