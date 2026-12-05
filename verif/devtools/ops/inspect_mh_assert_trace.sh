D=/opt/testharness/runs/hyp8-storamic-ckpt-boot-t1/output
ls -lh $D/trace* $D/*.traces 2>/dev/null || true
echo RVFI_HEADS
for f in $D/trace_rvfi_hart_*.dasm; do echo ===$f; tail -40 "$f" 2>/dev/null; done
echo DASM_TAIL
for f in $D/trace_hart_*.dasm; do echo ===$f; tail -30 "$f" 2>/dev/null; done
