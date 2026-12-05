#!/bin/bash
F=/opt/testharness/runs/hyp8-firmware-r116/output/build-linux-mc/platform/generic/firmware/fw_payload.elf
G=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin
$G/riscv-none-elf-objdump -d --start-address=0x80013380 --stop-address=0x80013420 $F 2>/dev/null | tail -50
echo "===== symbols near ====="
$G/riscv-none-elf-nm $F 2>/dev/null | awk '{print $1,$3}' | sort | awk 'strtonum("0x"$1)>=0x80013200 && strtonum("0x"$1)<=0x80013450'
echo "===== addr 0x800205b5 region syms ====="
$G/riscv-none-elf-nm $F 2>/dev/null | awk '{print $1,$3}' | sort | awk 'strtonum("0x"$1)>=0x80020000 && strtonum("0x"$1)<=0x80021000' | head -40
