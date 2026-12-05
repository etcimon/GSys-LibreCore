B=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93
sed -n '220,380p' "$B/crypto/jitterentropy-kcapi.c"
