for t in hyp8-lrscfix-aggregate-t1 hyp8-smtt0fix-aggregate-t1; do
  o=/opt/testharness/runs/$t/output
  echo "$t: objs=$(ls $o/model/*.o 2>/dev/null | wc -l) bin=$(ls $o/model/Variane_testharness 2>/dev/null | wc -l) results=$(ls $o/results.json 2>/dev/null | wc -l) lintErr=$(cat $o/lint-scalar.log $o/lint-smt2.log 2>/dev/null | grep -c '%Error')"
done
uptime | sed 's/.*load/load/'
ps -eo etimes,pcpu,args | grep -E "Variane_testharness .*tohost" | grep -v grep | cut -c1-150
