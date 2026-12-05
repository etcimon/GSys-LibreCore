B=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93
grep -n -E 'DATA_SIZE_BITS|jent_measure_jitter|jent_gen_entropy|jent_memaccess|jent_hash' "$B/crypto/jitterentropy.c" | head -80
sed -n '380,575p' "$B/crypto/jitterentropy.c"
