for t in hyp8-integ-poshead-camref2-stqloopfix hyp8-integ-poshead-camref2-stqloopfix2; do
 echo ===$t
 echo objects=$(find /opt/testharness/runs/$t/output/model -name '*.o' 2>/dev/null | wc -l) cpp=$(find /opt/testharness/runs/$t/output/model -name '*.cpp' 2>/dev/null | wc -l)
 ls -l /opt/testharness/runs/$t/output/model/Variane_testharness /opt/testharness/runs/$t/output/results.json 2>/dev/null || true
 tail -2 /opt/testharness/runs/$t/output/model/pgo-phase2.log 2>/dev/null || tail -2 /opt/testharness/runs/$t/output/model/build.log 2>/dev/null || true
done
uptime
