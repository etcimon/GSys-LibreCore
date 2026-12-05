import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd=r'''python3 - <<'PY2'
from pathlib import Path
b=Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf').read_bytes()
base=0xffffffff80000000
for va in [0xffffffff812a6098,0xffffffff812a6020,0xffffffff812dd6a0]:
 off=0x27000+(va-base)
 data=b[off:off+160]
 print(hex(va),'off',hex(off),repr(data.split(b'\0')[0]),'hex',data[:64].hex())
PY2'''
p=r.run(cmd,check=False,capture=True,timeout=25)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-400:])
r.close()
