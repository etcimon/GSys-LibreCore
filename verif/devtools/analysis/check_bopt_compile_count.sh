M=/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt/output/model
echo objs=$(find "$M" -maxdepth 1 -name '*.o' 2>/dev/null | wc -l) cpp=$(find "$M" -maxdepth 1 -name 'Vg6lc_testharness*.cpp' 2>/dev/null | wc -l)
ls -l "$M/Variane_testharness" 2>/dev/null || true
ps -eo pid,etime,pcpu,cmd | grep -E 'hyp8-integ-poshead-camref2-storamic-bopt|cc1plus' | grep -v grep | head -8 || true
ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt/output/results.json 2>/dev/null || true
