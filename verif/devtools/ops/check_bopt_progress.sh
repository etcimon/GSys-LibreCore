echo FILES
ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt/output/model/Variane_testharness /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt/output/results.json 2>/dev/null || true
echo PROCS
ps -eo pid,etime,pcpu,cmd | grep -E 'hyp8-integ-poshead-camref2-storamic-bopt|Vg6lc_testharness.mk|Variane_testharness' | grep -v grep | head -10 || true
echo BUILD_TAIL
tail -4 /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt/output/model/build.log 2>/dev/null | sed 's/ -/\n  -/g' | tail -20
echo TRAIN
ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt/output/model/pgo-train/train1.log 2>/dev/null || true
tail -20 /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt/output/model/pgo-train/train1.log 2>/dev/null || true
