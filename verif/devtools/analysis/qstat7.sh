echo exact; cat /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfixmini64-200/output/exact-watch.log 2>/dev/null
echo mini; grep cycprog /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfixmini64-200/output/run-hyp8.log 2>/dev/null|tail -1
echo integ2objs; echo $(find /opt/testharness/runs/hyp8-integ-poshead-camref2-stqloopfix2/output/model -name '*.o' 2>/dev/null|wc -l)/$(find /opt/testharness/runs/hyp8-integ-poshead-camref2-stqloopfix2/output/model -name '*.cpp' 2>/dev/null|wc -l)
