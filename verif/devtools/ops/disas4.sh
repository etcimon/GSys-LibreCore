#!/bin/bash
E=/opt/testharness/runs/localmc-stage/output/fw_payload.elf
TC=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin
echo "=== symbols 0x80010000-0x80014000 ==="
$TC/riscv-none-elf-nm "$E" 2>/dev/null | grep -E " [tT] " | sort | awk '{n=strtonum("0x"$1); if(n>=0x80010000 && n<=0x80014000) print}'
echo "=== disasm hot loop 0x80012880-0x80012e40 ==="
$TC/riscv-none-elf-objdump -d --start-address=0x80012880 --stop-address=0x80012e40 "$E" 2>/dev/null | grep -vE "^$|file format" | head -90
