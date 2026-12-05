echo canonical-uart; tail -30 /opt/testharness/runs/hyp8-bootwitness-camref-canonical2500r/output/uart.txt 2>/dev/null
echo cycles; grep cycprog /opt/testharness/runs/hyp8-bootwitness-camref-canonical2500r/output/run-hyp8.log 2>/dev/null|tail -1
echo exact; tail -1 /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfixmini64-200/output/exact-watch.log; tail -1 /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfix2mini64-200/output/exact-watch.log
