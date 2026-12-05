import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd=r'''python3 - <<'RP'
from pathlib import Path
b=Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf').read_bytes()
payload_file=0x27000; vbase=0xffffffff80000000
for va in [0xffffffff80a09881,0xffffffff80a09870,0xffffffff80a000b4,0xffffffff80ccedc8,0xffffffff80ccedd0,0xffffffff80ccede0]:
 off=va-vbase; fo=payload_file+off
 raw=b[fo:fo+80]
 s=raw.split(b'\0')[0]
 print(hex(va),repr(s),raw[:32].hex())
RP'''
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-1000:])
finally: r.close()
