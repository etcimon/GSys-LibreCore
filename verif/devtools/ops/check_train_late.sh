sleep 120
date -u +%FT%TZ
ps -o pid,etime,pcpu,stat,comm -p 1374659 2>/dev/null || echo training-done
echo gcda $(ls /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/pgo/*.gcda 2>/dev/null | wc -l)
tail -5 /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/build-harness.log 2>/dev/null
ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/pgo-train/train1.log
wc -c /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/pgo-train/train1.log
