import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd=r'''set -e
python3 - <<'RP'
from pathlib import Path
b=Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf').read_bytes()
# capture a wide kernel-image window covering 0xffffffff8002e8c0-8002e980
start=0x27000+0x2e8c0; end=0x27000+0x2e980
Path('/tmp/kfunc.bin').write_bytes(b[start:end])
RP
OBJ=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objdump
$OBJ -D -b binary -m riscv:rv64 --adjust-vma=0xffffffff8002e8c0 /tmp/kfunc.bin 2>&1 | head -120
'''
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-1000:])
finally: r.close()
