V=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux
nm -a "$V" 2>/dev/null|grep -E ' (state|next_state|victim|body_len|header_buf|name_buf|initrd_start|initrd_end|rootfs_initcall|do_populate_rootfs|populate_rootfs|unpack_to_rootfs)' | head -100
