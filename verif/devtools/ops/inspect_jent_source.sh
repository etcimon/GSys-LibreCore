B=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93
for f in crypto/jitterentropy.c crypto/jitterentropy-kcapi.c drivers/char/random.c; do echo ===$f; grep -n -E 'jent_entropy_init|jent_entropy_collector_alloc|jent_entropy_collector_free|crypto_sha3|rfc3686|ENTROPY_SAFETY|JITTER' "$B/$f" 2>/dev/null | head -50; done
