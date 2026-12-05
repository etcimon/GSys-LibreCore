B=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93
grep -E '^CONFIG_PREEMPT|^CONFIG_HZ_|^CONFIG_ASYNC' "$B/.config" 2>/dev/null | head -50
