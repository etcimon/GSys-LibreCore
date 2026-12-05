K=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93
for f in $K/arch/riscv/lib/memcpy.S $K/arch/riscv/lib/memcpy.c $K/lib/string.c; do [ -f $f ] && echo ===$f && sed -n '1,220p' $f | head -180; done
