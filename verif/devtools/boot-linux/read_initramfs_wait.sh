B=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93
sed -n '690,770p' "$B/init/initramfs.c"
sed -n '1595,1635p' "$B/init/main.c"
