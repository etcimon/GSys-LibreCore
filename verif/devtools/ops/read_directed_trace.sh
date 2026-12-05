D=/opt/testharness/runs/hyp8-storamic-ckpt-boot-t1/output
echo H2; cat "$D/trace_hart_2.dasm"
echo RV2; cat "$D/trace_rvfi_hart_02.dasm"
echo LOG; cat "$D/boot.log"
