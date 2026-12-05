cat /opt/testharness/runs/hyp8-storamic-ab-bopt4/output/bopt2.r1.log 2>/dev/null
ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/output/model/Variane_testharness /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/Variane_testharness
cat /opt/testharness/runs/hyp8-storamic-ab-bopt4/output/run_ab.out 2>/dev/null | tail -20
ps auxww | grep '/opt/testharness/runs/hyp8-storamic-ab-bopt4/output/run_ab.sh' | grep -v grep || true
