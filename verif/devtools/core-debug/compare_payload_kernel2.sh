python3 - <<'PY'
from pathlib import Path
fw=Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf').read_bytes()[0x27000:]
for f in ['/opt/testharness/smt2pkg/Image-openwrt-patched','/opt/testharness/smt2pkg/Image-openwrt-norand','/opt/testharness/smt2pkg/Image-openwrt-nohvc-patched','/opt/testharness/smt2pkg/Image-openwrt-nohvc-zempty']:
 p=Path(f)
 if not p.exists():continue
 b=p.read_bytes()
 for start in [0x40,0x1000,0x2000,0x10000]:
  pref=0
  for x,y in zip(fw[start:],b[start:]):
   if x!=y:break
   pref+=1
  print(p.name,'start',hex(start),'pref',pref,'firstdiff',hex(start+pref) if pref<1000000 else 'long')
 print()
PY
