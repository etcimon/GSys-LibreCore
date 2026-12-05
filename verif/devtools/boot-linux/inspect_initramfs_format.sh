python3 - <<'PY'
from pathlib import Path
import gzip,hashlib
kbuild=Path('/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93')
p=kbuild/'usr/initramfs_inc_data'
print('exists',p.exists())
if p.exists():
 b=p.read_bytes();print('len',len(b),'head',b[:16].hex(),'sha',hashlib.sha256(b).hexdigest())
 for off in [0,1,2,4]:
  try:
   d=gzip.decompress(b[off:]);print('gzip at',off,'rawlen',len(d),'rawhead',d[:16].hex(),'rawsha',hashlib.sha256(d).hexdigest());break
  except Exception as e: pass
 else: print('not gzip at small offsets')
 print('cpio magic ascii',b[:6])
PY
ls -l /opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/usr/initramfs* 2>/dev/null | head -20
