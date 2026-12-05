for d in hyp8-integ-poshead-camref2-storamic-bopt hyp8-integ-poshead-camref2-storamic-bopt2; do echo ===$d; stat /opt/testharness/runs/$d/output/model/pgo-train/train1.log 2>/dev/null | grep -E 'Birth|Modify'; done
stat /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/pgo-train/train1.log 2>/dev/null | grep -E 'Birth|Modify'
ps -o pid,etime,pcpu,stat,comm -p 1374659 2>/dev/null || echo bopt4-training-done
