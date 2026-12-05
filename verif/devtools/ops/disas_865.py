import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd="""
python3 -c "from pathlib import Path; b=Path('/opt/testharness/runs/fw1cpu-fasttime/output/fw_payload.elf').read_bytes(); Path('/tmp/k865.bin').write_bytes(b[0x27000+0x656000:0x27000+0x658500])"
OBJ=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objdump
$OBJ -D -b binary -m riscv:rv64 --adjust-vma=0xffffffff80656000 /tmp/k865.bin 2>/dev/null | grep ffffffff80657 | head -220
"""
p=r.run(cmd,check=False,capture=True,timeout=25)
print(p.stdout)
print(p.stderr[-500:])
r.close()
