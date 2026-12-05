for t in hyp8-bootwitness-camref-stqloopfixmini64-200 hyp8-bootwitness-camref-stqloopfix2mini64-200; do echo ===$t; grep cycprog /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null|tail -1; tail -2 /opt/testharness/runs/$t/output/exact-watch.log 2>/dev/null; done
grep cycprog /opt/testharness/runs/hyp8-bootwitness-camref-canonical2500r/output/run-hyp8.log 2>/dev/null|tail -1
