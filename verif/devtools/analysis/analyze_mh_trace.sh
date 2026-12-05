echo TRACE_SIZES
ls -lh /opt/testharness/runs/hyp8-storamic-ckpt-mh-t1/output/trace_hart_*.dasm /opt/testharness/runs/hyp8-storamic-ckpt-mh-t1/output/trace_rvfi_hart_*.dasm 2>/dev/null | head -20
echo CTRL_REFERENCES
for f in /opt/testharness/runs/hyp8-storamic-ckpt-mh-t1/output/trace_hart_0.dasm /opt/testharness/runs/hyp8-storamic-ckpt-mh-t1/output/trace_rvfi_hart_00.dasm; do
 echo ==$f
 grep -n -E '5000000|c0de010|sw|lw' "$f" 2>/dev/null | head -80
 echo --tail
 tail -60 "$f" 2>/dev/null
done
echo ELF_SAVE
riscv64-unknown-elf-objdump -d /opt/testharness/runs/hyp8-storamic-ckpt-mh-t1/output/elf/mh-oracle-peer-b.elf 2>/dev/null | grep -A8 -B8 -E 'c0de0101|50000000' | head -100 || true
