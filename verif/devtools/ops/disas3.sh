#!/bin/bash
E=/opt/testharness/runs/localmc-stage/output/fw_payload.elf
TC=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin
$TC/riscv-none-elf-readelf -h "$E" | grep -E "Entry|Type|Machine"
echo "=== key symbols ==="
$TC/riscv-none-elf-nm "$E" 2>/dev/null | grep -iE " (main|_start|fw_|opensbi|linux|kernel|sbi_|hart|park|spin|payload|second|smp|cpu|delegate|jump)" | head -40
echo "=== all text syms count + first/last ==="
$TC/riscv-none-elf-nm "$E" 2>/dev/null | grep -cE " [tT] "
$TC/riscv-none-elf-nm "$E" 2>/dev/null | grep -E " [tT] " | sort | head -15
echo "=== size ==="
ls -la "$E"
