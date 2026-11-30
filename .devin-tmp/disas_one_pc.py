import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
VA=int(sys.argv[1],0) if len(sys.argv)>1 else 0xffffffff8065f600
r=th.Remote(th.HOST); r.start_master()
try:
 cmd=f'''set -e
python3 - <<'RP'
from pathlib import Path
b=Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf').read_bytes()
va={VA}
off=0x27000+(va-0xffffffff80000000)-0x40
Path('/tmp/kone.bin').write_bytes(b[off:off+0x160])
RP
OBJ=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objdump
$OBJ -D -b binary -m riscv:rv64 --adjust-vma={hex(VA-0x40)} /tmp/kone.bin 2>&1 | sed -n '7,85p'
'''
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout[-5000:])
finally:r.close()
