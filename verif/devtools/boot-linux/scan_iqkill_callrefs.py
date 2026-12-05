import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd=r'''set -e
python3 - <<'RP'
from pathlib import Path
b=Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf').read_bytes()
# Broad kernel text range; raw payload mapping established from earlier disassembly.
start_vma=0xffffffff80000000; end_vma=0xffffffff80700000
start=0x27000+(start_vma-0xffffffff80000000); end=0x27000+(end_vma-0xffffffff80000000)
Path('/tmp/kscan.bin').write_bytes(b[start:end])
print('scanbytes',end-start)
RP
OBJ=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objdump
$OBJ -D -b binary -m riscv:rv64 --adjust-vma=0xffffffff80000000 /tmp/kscan.bin 2>/dev/null | grep -E '0xffffffff80361(?:200|314|0dc|1a2|492)|0xffffffff802c(?:05f6|076c)' | head -120
'''
p=r.run(cmd,check=False,capture=True,timeout=90)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-500:])
r.close()
