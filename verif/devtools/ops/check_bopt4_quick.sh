echo compile_objs $(ls /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/*.o 2>/dev/null | wc -l)
ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/Variane_testharness 2>/dev/null || true
tail -8 /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/build-harness.log 2>/dev/null || true
ps -o pid,etime,pcpu,stat,comm -p 1365546 2>/dev/null || true
