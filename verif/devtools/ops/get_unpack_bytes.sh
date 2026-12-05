V=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux
objdump -d --start-address=0xffffffff80801fbe --stop-address=0xffffffff80802020 "$V" 2>/dev/null | sed -n '1,35p'
