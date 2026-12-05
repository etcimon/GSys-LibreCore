python3 - <<'PY'
from pathlib import Path
import hashlib,os,subprocess,re
paths=[Path('/opt/testharness/runs/localmc-stage/output'),Path('/opt/testharness/cache/openwrt'),Path('/opt/testharness/cache/openwrt-overlay')]
for p in paths:
 print('===',p,'exists',p.exists())
 if p.exists():
  try:
   for x in sorted(p.iterdir(), key=lambda x:x.name)[:80]:
    try: print(x.name,'dir' if x.is_dir() else x.stat().st_size)
    except: pass
  except Exception as e: print('err',e)
fw=Path('/opt/testharness/runs/localmc-stage/output/fw_payload.elf')
if fw.exists():
 b=fw.read_bytes()
 print('fw sha256',hashlib.sha256(b).hexdigest(),'size',len(b))
 print('strings openwrt/linux')
 # printable strings around relevant markers, bounded
 import re
 ss=re.findall(rb'[ -~]{8,}',b)
 for pat in [b'OpenWrt',b'Linux version',b'initramfs',b'sifive',b'virt']:
  hits=[s.decode('ascii','replace')[:180] for s in ss if pat.lower() in s.lower()]
  print(pat.decode(),len(hits),hits[:4])
# openwrt products
src=Path('/opt/testharness/cache/openwrt')
for pat in ['bin/targets/sifiveu/generic/*kernel*','bin/targets/sifiveu/generic/*rootfs*','build_dir/target-riscv64_*/linux-sifiveu_generic/Image']:
 print('glob',pat)
 for x in sorted(src.glob(pat))[:12]:
  print(x, x.stat().st_size, hashlib.sha256(x.read_bytes()).hexdigest()[:16] if x.stat().st_size<300000000 else 'large')
# logs tail if any
for f in [Path('/opt/testharness/runs/openwrt-e3.log')]:
 print('log',f,f.exists(),f.stat().st_size if f.exists() else 0)
 if f.exists():
  data=f.read_bytes()[-3000:].decode('utf-8','replace')
  print(data)
PY
