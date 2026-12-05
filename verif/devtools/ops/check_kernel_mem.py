import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd=r'''python3 - <<'RP'
from pathlib import Path
p=Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf')
b=p.read_bytes()
payload_file=0x27000
payload_pa=0x80200000
for va in [0xffffffff80800130,0xffffffff80800140]:
 off=va-0xffffffff80000000
 pa=0x80200000+off
 fo=payload_file+(pa-payload_pa)
 q=int.from_bytes(b[fo:fo+8],'little')
 print(hex(va),'off',hex(off),'fileoff',hex(fo),'qword',hex(q),'bytes',b[fo:fo+8].hex())
 print('around',b[fo-16:fo+24].hex())
RP'''
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-1000:])
finally: r.close()
