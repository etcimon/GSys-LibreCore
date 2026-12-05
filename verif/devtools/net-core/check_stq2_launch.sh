echo watch; cat /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfix2mini64-200/output/watch.log 2>/dev/null
echo witness; cat /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfix2mini64-200/output/witness.json 2>/dev/null | head -40
echo run; grep cycprog /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfix2mini64-200/output/run-hyp8.log 2>/dev/null|tail -2; grep -a -E 'Active region|%Error' /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfix2mini64-200/output/run-hyp8.log 2>/dev/null|tail -2
echo mini1; grep cycprog /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfixmini64-200/output/run-hyp8.log 2>/dev/null|tail -1
