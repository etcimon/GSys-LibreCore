tail -25 /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/build-harness.log 2>/dev/null
ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/pgo 2>/dev/null | head || true
ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/pgo-train* /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/pgo/*.gcda 2>/dev/null | head || true
ps auxww | grep -E 'hyp8-integ-poshead-camref2-storamic-bopt4.*/Variane_testharness' | grep -v grep || true
