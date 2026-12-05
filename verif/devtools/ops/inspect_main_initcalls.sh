F=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/init/main.c
grep -n -E 'do_basic_setup|do_initcall_level|rootfs_initcall|wait_for_initramfs|run_init_process' "$F" | head -80
sed -n '1480,1585p' "$F" | head -120
