import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd=r'''set -e
python3 - <<'RP'
from pathlib import Path
b=Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf').read_bytes()
for name,va in [('a',0xffffffff8080ebc0),('b',0xffffffff801429c0)]:
 off=0x27000+(va-0xffffffff80000000)-0x40
 Path('/tmp/k'+name+'.bin').write_bytes(b[off:off+0x180])
RP
OBJ=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objdump
echo PC8080EC
$OBJ -D -b binary -m riscv:rv64 --adjust-vma=0xffffffff8080eb80 /tmp/ka.bin 2>&1 | sed -n '7,80p'
echo PC80142A
$OBJ -D -b binary -m riscv:rv64 --adjust-vma=0xffffffff80142980 /tmp/kb.bin 2>&1 | sed -n '7,80p'
'''
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout[-7000:])
finally:r.close()
