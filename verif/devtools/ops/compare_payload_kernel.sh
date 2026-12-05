python3 - <<'PY'
from pathlib import Path
import hashlib
fw=Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf').read_bytes()[0x27000:]
print('payload len',len(fw),'sha256',hashlib.sha256(fw).hexdigest())
for f in ['/opt/testharness/smt2pkg/Image-openwrt-patched','/opt/testharness/smt2pkg/Image-openwrt-norand','/opt/testharness/smt2pkg/Image-openwrt-nohvc-patched','/opt/testharness/smt2pkg/Image-openwrt-nohvc-zempty']:
 p=Path(f)
 if not p.exists():continue
 b=p.read_bytes(); n=min(len(b),len(fw)); same=fw[:n]==b
 pref=0
 for x,y in zip(fw,b):
  if x!=y:break
  pref+=1
 print(p.name,'len',len(b),'sha',hashlib.sha256(b).hexdigest(),'sameprefix',same,'firstdiff',pref,'firstpayload',fw[:16].hex(),'firstimg',b[:16].hex())
PY
