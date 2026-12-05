F=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/init/initramfs.c
if [ -f "$F" ]; then grep -n -E 'Unpacking initramfs|Freeing initrd|populate_rootfs|initramfs_async|wait_for_initramfs' "$F" | head -50; sed -n '650,760p' "$F" | head -120; else echo missing; fi
