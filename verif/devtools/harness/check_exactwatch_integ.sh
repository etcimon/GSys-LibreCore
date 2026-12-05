sleep 35
echo exact; cat /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfixmini64-200/output/exact-watch.log 2>/dev/null || true
echo integ2; tail -4 /opt/testharness/runs/hyp8-integ-poshead-camref2-stqloopfix2/output/build-harness.log 2>/dev/null; grep -E '"status"|modelSha256' /opt/testharness/runs/hyp8-integ-poshead-camref2-stqloopfix2/output/results.json 2>/dev/null | head -3
echo mini; grep cycprog /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfixmini64-200/output/run-hyp8.log 2>/dev/null|tail -1
