echo proc
ps auxww | grep -E 'hyp8-integ-poshead-camref2-storamic-bopt3' | grep -v grep | head -8 || true
echo harness
tail -30 /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt3/output/build-harness.log 2>/dev/null || echo no-build-log
echo runner
ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt3/output/model/Variane_testharness 2>/dev/null || true
cat /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt3/output/results.json 2>/dev/null || true
