NM=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-nm
K=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux
$NM -n $K | grep -E ' free_initmem| free_initrd_mem|free_reserved_area|do_retain_initrd|retain_initrd' | head -30
