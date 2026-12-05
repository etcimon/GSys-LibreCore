D=/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt/output/model/pgo-train
echo TRACE_234K
awk '$1+0>=233800 && $1+0<=235200 {print}' "$D/trace_hart_0.dasm" 2>/dev/null | head -100
echo RVFI_234K
awk '/^core/{print}' "$D/trace_rvfi_hart_00.dasm" 2>/dev/null | sed -n '1,3p' >/dev/null
# RVFI has no cycle in text; show surrounding hart trace only.
echo CURRENT_LAST
tail -2 "$D/trace_hart_0.dasm"
