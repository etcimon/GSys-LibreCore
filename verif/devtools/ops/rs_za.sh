f=/opt/testharness/runs/mc-lrscfix-amo-t1/output/mc_za64rs_independence.log
grep -E "\[hang\] cyc|SB head" $f | head -4 | cut -c1-250; grep -E "^\[cycprog\]" $f | tail -2
wc -l $f; tail -3 $f | cut -c1-200
ps -eo pid,etimes,args | grep "lrscfix-aggregate-t1/output/model/Variane" | grep -v grep | cut -c1-60
