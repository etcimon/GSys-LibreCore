V=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux
nm -a "$V" 2>/dev/null|grep -E ' (_text|_start|_end|_sinittext|_einittext|__init_begin|__init_end|init_task|swapper_pg_dir)$' | head -50
