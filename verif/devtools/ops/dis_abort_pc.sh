fw=/opt/testharness/runs/fw1cpu-openwrt-blshzmini64safe/output/fw_payload.elf
riscv64-unknown-elf-objdump -d "$fw" 2>/dev/null | grep -B8 -A12 -i '80037730:' | head -40 || true
riscv64-unknown-elf-nm "$fw" 2>/dev/null | awk '$1<="ffffffff80037730"' | tail -5 || true
