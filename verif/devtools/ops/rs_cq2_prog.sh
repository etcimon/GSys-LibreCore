echo "=== smt ==="
d=/opt/testharness/runs/mc-cycq2-smt-t1/output
python3 - <<'PY'
import json, os
p='/opt/testharness/runs/mc-cycq2-smt-t1/output/mc-directed-results.json'
if os.path.isfile(p):
    for n,e in json.load(open(p))['tests'].items():
        print(f"  {n:30s} {e.get('state'):8s} cyc={e.get('cycles')} progExit={e.get('progExit')}")
PY
[ -f $d/mc_smt_sibling_ilp.log ] && grep -E "SUCCESS|FAILED|mc_verdict" $d/mc_smt_sibling_ilp.log | tail -4
echo "=== bootprobe cycq2 (if started) ==="
L=/opt/testharness/runs/hyp8-bootprobe-cycq2-t1/output/run-hyp8.log
[ -f "$L" ] && { grep -E "^\[cycprog\].*gen_core\[0\]" "$L" | sed -E "s/.*(cyc=)/\1/" | awk '{print $1,$2,$3}' | paste - - | tail -10; } || echo "(not started yet)"
echo "=== l3 & l2hot ==="
for t in mc-cycq2-l3-t1:mc_l3_stride_scan mc-cycq2-l2hot-t1:mini_l2_hot_scan; do
  T=${t%%:*}; n=${t##*:}; f=/opt/testharness/runs/$T/output/$n.log
  echo "-- $n"
  grep -E "^\[cycprog\].*gen_core\[0\]" $f | sed -E "s/.*(cyc=)/\1/" | awk '{print $1,$2,$3}' | paste - - | tail -4
  grep -E "SUCCESS|FAILED|mc_verdict|mc_cache\]" $f | tail -4 | cut -c1-240
done
