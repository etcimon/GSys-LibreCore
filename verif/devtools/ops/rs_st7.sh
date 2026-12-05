ps -eo pid,etimes,pcpu,args | grep -E "Variane_testharness|run_hyp8|verilator_bin|cc1plus" | grep -v grep | cut -c1-230
for t in mc-lrscfix-cas-t1 mc-lrscfix-amo-t1 mc-smtt0fix-smt-t1 mc-smtt0fix-wall-t1 mc-smtt0fix-wall-t2; do
  d=/opt/testharness/runs/$t; echo "== $t"; ls $d/output 2>/dev/null | head -20
  for f in $(ls -t $d/output/*/*.log $d/output/*.log 2>/dev/null | head -4); do echo "-- $f ($(wc -l <$f) lines)"; grep -E "SUCCESS|FAIL|mc_verdict|\[hang\] cyc|tohost" $f | tail -3 | cut -c1-200; done
done
