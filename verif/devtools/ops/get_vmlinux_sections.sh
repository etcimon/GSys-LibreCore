V=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux
readelf -S "$V" 2>/dev/null | grep -E '\.init\.text|\.text|\.init\.data' | head -20
