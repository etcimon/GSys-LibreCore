import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd=r'''
OBJ=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-readelf
$OBJ -SW /opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf | grep -E '\.payload|\.text|\.rodata' | head -12
python3 - <<'RP'
from pathlib import Path
b=Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf').read_bytes()
# .payload observed file offset in prior work 0x27000; dump first bytes and frequent compression magics
p=b[0x27000:0x27000+64]
print('payload first64',p.hex())
print('gzip',p.find(bytes.fromhex('1f8b')),'xz',p.find(bytes.fromhex('fd377a585a')),'zstd',p.find(bytes.fromhex('28b52ffd')),'rimage',p[:16])
print('size',len(b))
RP
'''
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout[-4000:])
finally:r.close()
