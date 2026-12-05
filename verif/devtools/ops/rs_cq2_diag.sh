echo "=== mc-cycq2-smt-t1 ==="
d=/opt/testharness/runs/mc-cycq2-smt-t1/output
ls -lt $d/*.log 2>/dev/null | head -10
for f in $d/mc_smt_sibling_both_present.log $d/mc_smt_sibling_ilp.log; do
  [ -f "$f" ] || continue
  echo "-- $(basename $f) lines=$(wc -l < $f)"
  grep -E "SUCCESS|FAILED|mc_verdict|\[hang\] cyc=|SB head|\[cycprog\]|stall\]" "$f" | head -12 | cut -c1-240
  tail -6 "$f" | cut -c1-240
done
echo "=== mc-cycq2-l3-t1 ==="
f=/opt/testharness/runs/mc-cycq2-l3-t1/output/mc_l3_stride_scan.log
echo "lines=$(wc -l < $f)"
grep -E "^\[cycprog\].*gen_core\[0\]" $f | sed -E "s/.*(cyc=)/\1/" | awk '{print $1,$2,$3}' | paste - - | tail -5
grep -E "SUCCESS|FAILED|mc_verdict|mc_cache|\[hang\] cyc=.*gen_core\[0\]|SB head" $f | head -10 | cut -c1-260
echo "=== mc-cycq2-l2hot-t1 ==="
f=/opt/testharness/runs/mc-cycq2-l2hot-t1/output/mini_l2_hot_scan.log
echo "lines=$(wc -l < $f)"
grep -E "^\[cycprog\].*gen_core\[0\]" $f | sed -E "s/.*(cyc=)/\1/" | awk '{print $1,$2,$3}' | paste - - | tail -5
grep -E "SUCCESS|FAILED|mc_verdict|mc_cache|\[hang\] cyc=.*gen_core\[0\]|SB head" $f | head -10 | cut -c1-260
echo "=== remote ps ==="
ps -eo pid,etimes,pcpu,args | grep -E "Variane_testharnes[s]|run_hyp8_" | cut -c1-180
