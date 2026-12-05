import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd=r'''set -e
python3 - <<'RP'
from pathlib import Path
b=Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf').read_bytes()
def ext(name,a,z):
 s=0x27000+(a-0xffffffff80000000); e=0x27000+(z-0xffffffff80000000)
 Path('/tmp/'+name).write_bytes(b[s:e])
ext('kx1.bin',0xffffffff80361000,0xffffffff80361580)
ext('kx2.bin',0xffffffff80150a00,0xffffffff80150d00)
ext('kx3.bin',0xffffffff80657a80,0xffffffff80657d20)
ext('kx4.bin',0xffffffff8065f580,0xffffffff8065f800)
RP
OBJ=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objdump
for spec in 'kx1.bin 0xffffffff80361000' 'kx2.bin 0xffffffff80150a00' 'kx3.bin 0xffffffff80657a80' 'kx4.bin 0xffffffff8065f580'; do
 set -- $spec; echo ==== $1; $OBJ -D -b binary -m riscv:rv64 --adjust-vma=$2 /tmp/$1 2>&1 | sed -n '1,280p'; done
'''
 p=r.run(cmd,check=False,capture=True,timeout=35)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-300:])
finally: r.close()
