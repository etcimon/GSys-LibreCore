OBJ=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objdump
K=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux
$OBJ -d --start-address=0xffffffff80003d72 --stop-address=0xffffffff80003e20 $K 2>/dev/null | tail -30
python3 - <<'PY'
from pathlib import Path
b=Path('/opt/testharness/smt2pkg/Image-openwrt-nohvc-zempty-xrd64-mvmemcpy-a8cpio').read_bytes()
for off in [0x3d72,0xa0092c]:print(hex(off),b[off:off+16].hex())
PY
