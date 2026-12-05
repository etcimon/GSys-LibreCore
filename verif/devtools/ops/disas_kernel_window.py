import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd=r'''set -e
python3 - <<'RP'
from pathlib import Path
b=Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf').read_bytes()
# payload file offset 0x27000; kernel offset 0x7fffc0..0x8001c0 around VA 0xffffffff80800000
start=0x27000+0x7ff000
end=0x27000+0x800300
Path('/tmp/kwin.bin').write_bytes(b[start:end])
RP
OBJ=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objdump
$OBJ -D -b binary -m riscv:rv64 --adjust-vma=0xffffffff807ff000 /tmp/kwin.bin 2>&1 | sed -n '75,180p'
'''
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-1000:])
finally: r.close()
