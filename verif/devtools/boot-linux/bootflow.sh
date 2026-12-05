llvm-objdump-18 -t /opt/testharness/runs/localmc-stage/output/fw_payload.elf 2>/dev/null | grep -E '^0000000080[01]' | awk '{print substr($1,9), $NF}' | sort | awk '!seen[$2]++' > /tmp/syms.txt
echo "--- key boot functions:"
grep -iE 'coldboot|warmboot|sbi_init|banner|platform_print|fdt_parse|irqchip|timer_|ipi_|serial|domain|hsm' /tmp/syms.txt | head -22
echo "--- scan region 0x12000-0x14500:"
awk '$1 >= "00012000" && $1 <= "00014500"' /tmp/syms.txt
echo "--- what is at 0x49dc, 0x4b36, 0xaf0e (non-scan pcs seen post-banner):"
for pc in 000049dc 00004b36 0000af0e 000124e0; do awk -v p=$pc '$1 <= p' /tmp/syms.txt | tail -1; done
