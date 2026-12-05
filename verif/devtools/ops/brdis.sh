#!/bin/bash
E=/opt/testharness/runs/mc-pipefix-brfix-t1/output/elf/mc_branchy.elf
TC=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin
$TC/riscv-none-elf-objdump -d --start-address=0x80000140 --stop-address=0x80000200 "$E" 2>/dev/null | grep -vE "file format|^$"
echo "=== symbols ==="
$TC/riscv-none-elf-nm "$E" 2>/dev/null | sort | head -20
