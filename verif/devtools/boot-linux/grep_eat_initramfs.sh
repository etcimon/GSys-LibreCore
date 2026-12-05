B=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93
grep -n -E '\beat\b|shmem_undo_range|write_buffer|copy_page_from_iter' "$B/init/initramfs.c" "$B/mm/shmem.c" 2>/dev/null | head -60
