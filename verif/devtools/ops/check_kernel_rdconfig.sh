grep -E 'CONFIG_RD_(GZIP|LZ4|XZ|ZSTD|LZO|BZIP2|LZMA)' /opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/.config 2>/dev/null | head -20
grep -E 'CONFIG_INITRAMFS_COMPRESSION' /opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/.config 2>/dev/null | head -20
