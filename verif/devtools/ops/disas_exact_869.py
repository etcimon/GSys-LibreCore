import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd=r'''python3 - <<'RP'
from pathlib import Path
b=Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf').read_bytes()
a=0xffffffff802868d0; z=0xffffffff802869d0
s=0x27000+(a-0xffffffff80000000); e=0x27000+(z-0xffffffff80000000)
Path('/tmp/k869.bin').write_bytes(b[s:e])
RP
/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objdump -D -b binary -m riscv:rv64 --adjust-vma=0xffffffff802868d0 /tmp/k869.bin 2>/dev/null | sed -n '1,180p'
'''
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout)
r.close()
