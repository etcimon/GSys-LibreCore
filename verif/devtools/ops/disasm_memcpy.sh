V=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux
O=/opt/testharness/cache/openwrt-norand/staging_dir/toolchain-riscv64_riscv64_gcc-13.3.0_musl/bin/riscv64-openwrt-linux-musl-objdump
$O -d --start-address=0xffffffff80657780 --stop-address=0xffffffff80657920 "$V" 2>/dev/null | sed -n '1,160p'
