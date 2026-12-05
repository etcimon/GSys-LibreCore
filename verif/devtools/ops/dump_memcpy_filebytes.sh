V=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux
python3 - <<'PY'
from pathlib import Path
p=Path('/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux')
b=p.read_bytes()
# .text vaddr ffffffff80002000 file off 0x3000; memcpy vaddr ffffffff80657788
for va in [0xffffffff80657788,0xffffffff80657798,0xffffffff80657880]:
 off=0x3000+(va-0xffffffff80002000)
 print(hex(va),hex(off),b[off:off+32].hex())
PY
