D=/opt/testharness/runs/hyp8-storamic-ckpt-boot-t1/output
for f in $D/trace_rvfi_hart_02.dasm $D/trace_rvfi_hart_00.dasm $D/trace_hart_2.dasm; do
 echo ===$f===
 wc -l "$f" 2>/dev/null || true
 head -3 "$f" 2>/dev/null
 echo '--around 234401--'
 awk '$0 ~ /234[0-9][0-9][0-9]/ || NR<5 {print}' "$f" 2>/dev/null | head -40
 echo '--tail--'
 tail -30 "$f" 2>/dev/null
done
