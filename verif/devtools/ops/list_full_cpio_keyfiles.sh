CPIO=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/usr/initramfs_data.cpio
cpio -it < "$CPIO" 2>/dev/null | grep -E '(^|/)(init|sh|busybox|procd|ubox|libubus|rcS|inittab)$|etc/init.d|bin/sh|sbin/procd' | head -80
echo count $(cpio -it < "$CPIO" 2>/dev/null | wc -l)
