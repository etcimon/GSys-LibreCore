K=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93
grep -n -E 'ramdisk_execute_command|execute_command|rdinit|run_init_process|prepare_namespace|kernel_init_freeable' $K/init/main.c | tail -80
sed -n '1490,1605p' $K/init/main.c
