for tag_file in \
  mc-cycq2-l2hot-t1:mini_l2_hot_scan.log \
  mc-cycq2-l3-t1:mc_l3_stride_scan.log \
  hyp8-bootprobe-cycq2-t1:run-hyp8.log; do
  tag=${tag_file%%:*}; fn=${tag_file##*:}
  f=/opt/testharness/runs/$tag/output/$fn
  echo "======================================== $tag / $fn ========================================"
  grep -E "SUCCESS|FAILED|\*\*\* \[mc_|\[smt-drain\] FINAL|\[stall-census\] final|\[equiv\]|\[lsq-ev-miss\]|\[smt-stall\]|\[l2-stall\]|\[coh-stall\]|\[xbar-|\[ptw-err\]|\[mmu-ife\]|%Error|%Warning" "$f" | head -60
done

echo "=== Check cycq2 bootprobe per-hart last_pc trajectory ==="
L=/opt/testharness/runs/hyp8-bootprobe-cycq2-t1/output/run-hyp8.log
grep -E "^\[cycprog\].*gen_core\[0\]" "$L" | sed -E "s/.*(cyc=)/\1/" | paste - - | tail -25

echo "=== Check if any other cores in bootprobe made progress or stalled ==="
grep -E "^\[cycprog\].*gen_core\[[123]\]" "$L" | sed -E "s/.*gen_core\[([0-9]+)\].*(cyc=.*)/c\1 \2/" | tail -16
