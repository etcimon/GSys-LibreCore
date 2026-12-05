NM=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-nm
K=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux
$NM -n $K | awk '$1>="ffffffff80003c80" && $1<="ffffffff80003f00"'
echo initrd_neighbours
$NM -n $K | awk '$1>="ffffffff80802a80" && $1<="ffffffff80802c80"'
