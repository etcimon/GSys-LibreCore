import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd=r'''set -e
python3 - <<'RP'
from pathlib import Path
b=Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf').read_bytes()
# kernel virtual pc 0xffffffff80xxxxxx maps into .payload at file offset 0x27000+xxxxxx
start_vma=0xffffffff802c0000; end_vma=0xffffffff802c2200
start=0x27000+(start_vma-0xffffffff80000000); end=0x27000+(end_vma-0xffffffff80000000)
Path('/tmp/kcur.bin').write_bytes(b[start:end])
print('offsets',hex(start),hex(end),'len',end-start)
RP
OBJ=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objdump
$OBJ -D -b binary -m riscv:rv64 --adjust-vma=0xffffffff802c0000 /tmp/kcur.bin 2>&1 | sed -n '1,260p'
'''
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-1000:])
finally: r.close()
