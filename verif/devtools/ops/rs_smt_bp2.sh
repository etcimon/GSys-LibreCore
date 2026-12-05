d=/opt/testharness/runs/mc-cycq2-smt-t1/output
cat $d/mc-directed-results.json 2>/dev/null | head -60
echo "=== smt ps ==="
ps -eo pid,etimes,args | grep "mc-cycq2-smt-t1" | grep -v grep
echo "=== last 15 lines of mc_smt_sibling_both_present.log ==="
tail -15 $d/mc_smt_sibling_both_present.log | cut -c1-240
echo "=== trace_hart_0.dasm tail ==="
tail -10 $d/trace_hart_0.dasm 2>/dev/null | cut -c1-200
echo "=== trace_rvfi_hart_00.dasm size/mtime ==="
ls -la $d/trace* 2>/dev/null | head -12
echo "=== also check l3 and l2hot progress ==="
for t in mc-cycq2-l3-t1:mc_l3_stride_scan mc-cycq2-l2hot-t1:mini_l2_hot_scan; do
  T=${t%%:*}; n=${t##*:}; f=/opt/testharness/runs/$T/output/$n.log
  echo "-- $n"
  grep -E "^\[cycprog\].*gen_core\[0\]" $f | sed -E "s/.*(cyc=)/\1/" | awk '{print $1,$2,$3}' | paste - - | tail -3
  grep -E "SUCCESS|FAILED|mc_cache\]" $f | tail -3 | cut -c1-240
done
