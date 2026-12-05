D=/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt/output/model/pgo-train
echo TRACE_HEAD
head -40 "$D/trace_hart_0.dasm"
echo TRACE_TAIL
tail -80 "$D/trace_hart_0.dasm"
echo RVFI_TAIL
tail -80 "$D/trace_rvfi_hart_00.dasm"
echo MEM_ACCESS
grep -n -E 'store|load|sw |sd |lw |ld |10040|80000000' "$D/trace_hart_0.dasm" | head -100
