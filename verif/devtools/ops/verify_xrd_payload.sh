python3 - <<'PY'
from pathlib import Path
import hashlib
elf=Path('/opt/testharness/runs/fw1cpu-openwrt-initblj12xrd/output/fw_payload.elf')
b=elf.read_bytes();print('elf len',len(b),'sha',hashlib.sha256(elf.read_bytes()).hexdigest())
raw=Path('/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/usr/initramfs_data.cpio').read_bytes()
idx=b.find(raw[:4096]);print('cpio first4k file offset',hex(idx) if idx>=0 else idx)
# expected .payload file offset appears around 0x27000 plus 30MiB padding.
for off in [0x27000,0x27000+0x1e00000]:
 print('bytes',hex(off),b[off:off+16].hex())
print('cpio exact segment present',b.find(raw[:65536])>=0)
PY
TC=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin
$TC/riscv-none-elf-readelf -S /opt/testharness/runs/fw1cpu-openwrt-initblj12xrd/output/fw_payload.elf 2>/dev/null | grep -E '\.payload|\.rodata|\.text' | head -8
echo dtb
dtc -I dtb -O dts /opt/testharness/smt2pkg/lean/g6lc-hyp8-initblj12xrd.dtb 2>/dev/null | grep -E 'initrd|reserved-memory|firmware@|memory@' -A4 | head -50
