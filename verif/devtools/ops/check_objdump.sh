for x in riscv64-unknown-elf-objdump riscv64-linux-gnu-objdump llvm-objdump objdump; do command -v $x 2>/dev/null && echo have-$x; done
ls -l /opt/testharness/runs/fw1cpu-openwrt-blshzmini64safe/output/fw_payload.elf 2>/dev/null
