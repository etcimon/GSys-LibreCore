ls /opt/openwrt/build_dir/target-riscv64-unknown-linux-musl/linux-*/linux-*/vmlinux 2>/dev/null | head -3
ls /opt/testharness/linux*/vmlinux /opt/linux*/vmlinux 2>/dev/null | head -3
command -v riscv64-openwrt-linux-musl-addr2line 2>/dev/null || command -v riscv64-unknown-linux-gnu-addr2line 2>/dev/null || true
