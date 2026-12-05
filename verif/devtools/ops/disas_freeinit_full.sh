OBJ=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objdump
K=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux
$OBJ -d --disassemble=free_initmem $K 2>/dev/null | sed -n '1,100p'
echo freeinitrd
$OBJ -d --disassemble=free_initrd_mem $K 2>/dev/null | sed -n '1,90p'
