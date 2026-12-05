TC=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin
$TC/riscv-none-elf-readelf -S /opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf 2>/dev/null | grep -E '\.dtb|\.rodata|\.text|\.payload|\.tohost' | head -40
echo symbols
$TC/riscv-none-elf-nm /opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf 2>/dev/null | grep -E 'tohost|fdt|payload' | head -30
