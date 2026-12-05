python3 - <<'PY'
from pathlib import Path
import gzip,hashlib
p=Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf');b=p.read_bytes()
# .payload file offset 0x27000 + (0x84000000-0x80200000)
off=0x27000+(0x84000000-0x80200000);end=off+0xe3800
x=b[off:end]
print('off',hex(off),'len',len(x),'head',x[:32].hex(),'sha',hashlib.sha256(x).hexdigest())
print('ascii',x[:16])
try:
 d=gzip.decompress(x);print('gzip raw len',len(d),'head',d[:16], 'sha',hashlib.sha256(d).hexdigest())
except Exception as e:print('not-gzip',e)
print('nonzero',sum(1 for z in x if z),'tail',x[-32:].hex())
PY
