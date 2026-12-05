OD=$(ls /opt/testharness/toolchains/xpack-riscv-none-elf-gcc-*/bin/riscv-none-elf-objdump 2>/dev/null | tail -1)
ELF=/opt/testharness/runs/hyp8-firmware-r116/output/build-linux-mc/platform/generic/firmware/fw_payload.elf
echo "== fdt_offset_ptr tail =="
$OD -d --start-address=0x80012920 --stop-address=0x80012968 $ELF | tail -28
echo "== _wait_for_boot_hart =="
$OD -d --start-address=0x800002d4 --stop-address=0x80000310 $ELF | tail -24
echo "== xbarprobe build =="
cd /opt/testharness/runs/hyp8-xbarprobe-aggregate-t1/output; ls model/*.o 2>/dev/null | wc -l; ls -la model/Variane_testharness 2>/dev/null || echo NO_BINARY; grep -c "\.o:" model/Vg6lc_testharness_classes.mk 2>/dev/null; grep -cE "^\s+Vg6lc_testharness.*\\$" model/Vg6lc_testharness_classes.mk; uptime
