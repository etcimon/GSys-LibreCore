import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd=r'''set -e
python3 - <<'RP'
from pathlib import Path
b=Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf').read_bytes()
start_vma=0xffffffff802bd000; end_vma=0xffffffff802c3200
start=0x27000+(start_vma-0xffffffff80000000); end=0x27000+(end_vma-0xffffffff80000000)
Path('/tmp/kregion.bin').write_bytes(b[start:end])
RP
OBJ=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objdump
$OBJ -D -b binary -m riscv:rv64 --adjust-vma=0xffffffff802bd000 /tmp/kregion.bin 2>&1
'''
 p=r.run(cmd,check=False,capture=True,timeout=35)
 open('/mnt/e/cva6/.devin-tmp/kdisas_802bd_802c.txt','w').write(p.stdout)
 print('wrote',len(p.stdout),'stderr',p.stderr[-300:])
finally: r.close()
