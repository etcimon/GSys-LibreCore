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
ext('kc1.bin',0xffffffff80360000,0xffffffff80362500)
ext('kc2.bin',0xffffffff80150000,0xffffffff80151800)
ext('kc3.bin',0xffffffff80657000,0xffffffff80660500)
RP
OBJ=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objdump
for spec in 'kc1.bin 0xffffffff80360000' 'kc2.bin 0xffffffff80150000' 'kc3.bin 0xffffffff80657000'; do
 set -- $spec; echo ==== $1; $OBJ -D -b binary -m riscv:rv64 --adjust-vma=$2 /tmp/$1 2>&1 | sed -n '1,360p'; done
'''
 p=r.run(cmd,check=False,capture=True,timeout=35)
 open('/mnt/e/cva6/.devin-tmp/kdisas_callers.txt','w').write(p.stdout)
 print('wrote',len(p.stdout),'stderr',p.stderr[-300:])
finally: r.close()
