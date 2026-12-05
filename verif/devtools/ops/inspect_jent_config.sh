B=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93
grep -E 'CONFIG_CRYPTO_JITTERENTROPY|CONFIG_CRYPTO_SHA3|CONFIG_CRYPTO_MANAGER|CONFIG_RANDOM_TRUST' "$B/.config" 2>/dev/null | head -80
sed -n '70,115p' "$B/crypto/jitterentropy.c"
sed -n '250,330p' "$B/crypto/jitterentropy.c"
