echo processes
ps auxww | grep -E 'hyp8-integ-poshead-camref2-storamic-bopt2|run_hyp8_integration|Variane_testharness' | grep -v grep | head -20 || true
echo results
cat /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/output/results.json 2>/dev/null || true
echo
ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/output/model/Variane_testharness 2>/dev/null || true
echo buildtail
tail -20 /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/output/build-harness.log 2>/dev/null || true
