python3 - <<'PY'
from pathlib import Path
import hashlib,struct
elfp=Path('/opt/testharness/runs/fw1cpu-openwrt-initblj12xrdl7z0/output/fw_payload.elf')
b=elfp.read_bytes();print('elf len',len(b),'sha',hashlib.sha256(b).hexdigest())
raw=Path('/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/usr/initramfs_data.cpio').read_bytes()
idx=b.find(raw[:4096]);print('cpio first4k file offset',hex(idx) if idx>=0 else idx,'exact64k',b.find(raw[:65536])>=0)
empty=Path('/opt/testharness/smt2pkg/emptyrd.cpio').read_bytes();ei=b.find(empty[:128]);print('empty cpio header present',hex(ei) if ei>=0 else ei,'trailer',empty.find(b'TRAILER!!!'))
k=Path('/opt/testharness/smt2pkg/Image-openwrt-nohvc-zempty').read_bytes();size_off=0xffffffff80d10840-0xffffffff80000000
print('patched embedded size',struct.unpack_from('<Q',k,size_off)[0],'expected',len(empty),'kernel_sha',hashlib.sha256(k).hexdigest())
print('kernel bytes in elf',b.find(k[:65536])>=0)
PY
TC=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin
$TC/riscv-none-elf-readelf -S /opt/testharness/runs/fw1cpu-openwrt-initblj12xrdl7z0/output/fw_payload.elf 2>/dev/null | grep -E '\.payload|\.rodata|\.text' | head -8
echo dtb
dtc -I dtb -O dts /opt/testharness/smt2pkg/lean/g6lc-hyp8-initblj12xrdl7.dtb 2>/dev/null | grep -E 'linux,initrd|bootargs' | head -5
