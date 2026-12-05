D=/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt/output/model/pgo-train
ls -lh "$D/trace_hart_0.dasm" "$D/trace_rvfi_hart_00.dasm"
echo LAST; tail -3 "$D/trace_hart_0.dasm"
echo ERR; grep -a '%Error\|Assertion' "$D/train1.log" | tail -10 || true
