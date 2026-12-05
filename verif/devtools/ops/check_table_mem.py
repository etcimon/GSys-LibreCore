import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd=r'''python3 - <<'RP'
from pathlib import Path
p=Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf')
b=p.read_bytes()
payload_file=0x27000; payload_pa=0x80200000; vbase=0xffffffff80000000; pbase=0x80200000
for va in [0xffffffff80a0c5e0,0xffffffff80a0c5e8,0xffffffff80a0c5f0,0xffffffff80a0ba10,0xffffffff80a0ba20]:
 off=va-vbase; pa=pbase+off; fo=payload_file+(pa-payload_pa)
 print(hex(va),'off',hex(off),'fileoff',hex(fo),'qwords',hex(int.from_bytes(b[fo:fo+8],'little')),hex(int.from_bytes(b[fo+8:fo+16],'little')),'bytes',b[fo:fo+24].hex())
# dump final table entry struct
va=0xffffffff80a0c5e0; off=va-vbase; fo=payload_file+off
print('entry final',b[fo:fo+24].hex(), [hex(int.from_bytes(b[fo+i:fo+i+8],'little')) for i in (0,8,16)])
RP'''
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-1000:])
finally: r.close()
