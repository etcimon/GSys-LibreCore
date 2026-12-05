ls /opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/*objdump* 2>/dev/null
/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objdump -v 2>/dev/null | head -2 || true
