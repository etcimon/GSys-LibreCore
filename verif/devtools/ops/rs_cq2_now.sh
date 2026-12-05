echo "=== cycq2 smt results ==="
p=/opt/testharness/runs/mc-cycq2-smt-t1/output/mc-directed-results.json
[ -f "$p" ] && python3 -c "import json; d=json.load(open('$p'))['tests']; [print(f'  {n:30s} {e.get(\"state\"):8s} cyc={e.get(\"cycles\")} progExit={e.get(\"progExit\")}') for n,e in d.items()]"
echo "=== bootprobe cycq2 ==="
L=/opt/testharness/runs/hyp8-bootprobe-cycq2-t1/output/run-hyp8.log
if [ -f "$L" ]; then
  grep -E "^\[cycprog\].*gen_core\[0\]" "$L" | sed -E "s/.*(cyc=)/\1/" | awk '{print $1,$2,$3}' | paste - - | tail -15
  grep -E "SUCCESS|FAILED|OpenSBI|Platform Name|Boot HART" "$L" | head -5 | cut -c1-160
else
  echo "(not started yet)"
fi
echo "=== l3 & l2hot ==="
for t in mc-cycq2-l3-t1:mc_l3_stride_scan mc-cycq2-l2hot-t1:mini_l2_hot_scan; do
  T=${t%%:*}; n=${t##*:}; f=/opt/testharness/runs/$T/output/$n.log
  echo "-- $n"
  grep -E "^\[cycprog\].*gen_core\[0\]" $f | sed -E "s/.*(cyc=)/\1/" | awk '{print $1,$2,$3}' | paste - - | tail -4
  grep -E "SUCCESS|FAILED|mc_verdict|mc_cache\]" $f | tail -4 | cut -c1-260
done
echo "=== check any one_cycle_select or %Error in recent logs ==="
grep -l "one_cycle_select not one-hot\|ex_stage:" /opt/testharness/runs/mc-*/output/*.log /opt/testharness/runs/hyp8-bootprobe-*/output/*.log 2>/dev/null | head -10
echo "=== ps ==="
ps -eo pid,etimes,pcpu,args | grep -E "Variane_testharnes[s]|run_hyp8_" | cut -c1-180
