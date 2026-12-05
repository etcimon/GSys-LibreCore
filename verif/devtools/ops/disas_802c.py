import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
for name,a,b in [('r802c28',0xffffffff802c27c0,0xffffffff802c2a20),('r802c07',0xffffffff802c0780,0xffffffff802c0a00),('r802bde',0xffffffff802bde00,0xffffffff802be220)]:
 cmd=f"""python3 - <<'RP'
from pathlib import Path
bb=Path('/opt/testharness/runs/fw1cpu-fasttime/output/fw_payload.elf').read_bytes()
start=0x27000+({a:#x}-0xffffffff80000000); end=0x27000+({b:#x}-0xffffffff80000000)
Path('/tmp/{name}.bin').write_bytes(bb[start:end])
RP
OBJ=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objdump
$OBJ -D -b binary -m riscv:rv64 --adjust-vma={a:#x} /tmp/{name}.bin 2>/dev/null | sed -n '7,180p'
"""
 p=r.run(cmd,check=False,capture=True,timeout=30);print('====',name);print(p.stdout)
r.close()
