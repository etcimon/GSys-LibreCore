#!/bin/bash
G=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin
E=/opt/testharness/runs/mc-shootdown-mc2/output/elf/mc_smode_shootdown.elf
echo "===== shootdown 0x80000160-0x80000230 ====="
$G/riscv-none-elf-objdump -d --start-address=0x80000160 --stop-address=0x80000240 $E 2>/dev/null | grep -E "80000|<" | tail -60
