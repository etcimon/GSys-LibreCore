python3 - <<'PY'
from pathlib import Path
for p in ['/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf','/opt/testharness/runs/fw1cpu-openwrt-initblj12r2/output/fw_payload.elf']:
 b=Path(p).read_bytes();magic=bytes.fromhex('d00dfeed');pos=[];i=0
 while 1:
  i=b.find(magic,i)
  if i<0:break
  pos.append(i);i+=1
 print(p,'size',len(b),'magic_file_offsets',pos[:10])
PY
TC=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin
for f in /opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf /opt/testharness/runs/fw1cpu-openwrt-initblj12r2/output/fw_payload.elf; do echo ===$f; $TC/riscv-none-elf-readelf -S "$f" 2>/dev/null | grep -E '\.text|\.rodata|\.payload' | head -8; done
