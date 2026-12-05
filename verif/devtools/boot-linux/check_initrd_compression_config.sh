B=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93
grep -E '^CONFIG_(RD_|INITRAMFS_COMPRESSION|DECOMPRESS)' "$B/.config" 2>/dev/null | head -80
command -v zstd || true; command -v lz4 || true
