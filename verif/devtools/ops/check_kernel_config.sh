B=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93
for x in CONFIG_BLK_DEV_RAM CONFIG_BLK_DEV_RAM_SIZE CONFIG_EXT4_FS CONFIG_SQUASHFS CONFIG_INITRAMFS_COMPRESSION_NONE CONFIG_BLK_DEV_INITRD CONFIG_DEVTMPFS CONFIG_DEVTMPFS_MOUNT;do grep "^$x" "$B/.config" 2>/dev/null||echo "$x missing";done
