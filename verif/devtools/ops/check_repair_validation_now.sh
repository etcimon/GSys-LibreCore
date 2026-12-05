for t in hyp8-integ-poshead-camref2-stqloopfix hyp8-integ-poshead-camref2-stqloopfix2; do
 echo ===$t
 cat /opt/testharness/runs/$t/output/results.json 2>/dev/null | head -20 || true
 ls -l /opt/testharness/runs/$t/output/model/Variane_testharness 2>/dev/null || true
 ps -eo pid,stat,etime,pcpu,args | grep "$t" | grep -v grep | grep -E 'make|cc1plus|Variane|run_hyp8' | head -4 | sed -E 's/(.{170}).*/\1/'
done
echo ===watchers
for w in hyp8-bootwitness-camref-stqloopfixmini64-200 hyp8-bootwitness-camref-stqloopfix2mini64-200; do echo ---$w; cat /opt/testharness/runs/$w/output/watch.log 2>/dev/null; cat /opt/testharness/runs/$w/output/witness.json 2>/dev/null | head -18; tail -15 /opt/testharness/runs/$w/output/run-hyp8.log 2>/dev/null; done
