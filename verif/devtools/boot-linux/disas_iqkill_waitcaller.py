import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd=r'''set -e
python3 - <<'RP'
from pathlib import Path
b=Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf').read_bytes()
for name,a,z in [('kw1.bin',0xffffffff80286600,0xffffffff80286c80),('kw2.bin',0xffffffff803622f0,0xffffffff80362580),('kw3.bin',0xffffffff80362b00,0xffffffff80362d20)]:
 s=0x27000+(a-0xffffffff80000000); e=0x27000+(z-0xffffffff80000000)
 Path('/tmp/'+name).write_bytes(b[s:e])
RP
OBJ=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objdump
for spec in 'kw1.bin 0xffffffff80286600' 'kw2.bin 0xffffffff803622f0' 'kw3.bin 0xffffffff80362b00'; do
 set -- $spec; echo ==== $1; $OBJ -D -b binary -m riscv:rv64 --adjust-vma=$2 /tmp/$1 2>&1 | sed -n '1,280p'; done
'''
 p=r.run(cmd,check=False,capture=True,timeout=35)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-300:])
finally: r.close()
