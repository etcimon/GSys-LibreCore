import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
a=0xffffffff804aae80; b=0xffffffff804ab280
cmd=f"""python3 - <<'RP'
from pathlib import Path
bb=Path('/opt/testharness/runs/fw1cpu-fasttime/output/fw_payload.elf').read_bytes()
start=0x27000+({a:#x}-0xffffffff80000000); end=0x27000+({b:#x}-0xffffffff80000000)
Path('/tmp/rtimer.bin').write_bytes(bb[start:end])
RP
OBJ=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objdump
$OBJ -D -b binary -m riscv:rv64 --adjust-vma={a:#x} /tmp/rtimer.bin 2>/dev/null | sed -n '7,380p'
"""
p=r.run(cmd,check=False,capture=True,timeout=30); print(p.stdout)
r.close()
