B=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93
grep -nE 'async_synchronize|do_basic_setup|kernel_init_freeable|run_init_process|populate_rootfs' "$B/init/main.c" "$B/init/initramfs.c" 2>/dev/null|head -60
sed -n '1500,1595p' "$B/init/main.c"
