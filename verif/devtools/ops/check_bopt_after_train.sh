R=/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt
T=$R/output/model/pgo-train/train1.log
echo RESULTS; ls -l "$R/output/results.json" 2>/dev/null || true; test -f "$R/output/results.json" && cat "$R/output/results.json" | head -80
echo MODEL; ls -l "$R/output/model/Variane_testharness" 2>/dev/null || true
echo PROCS; ps -eo pid,etime,pcpu,cmd | grep -E 'hyp8-integ-poshead-camref2-storamic-bopt|Vg6lc_testharness.mk' | grep -v grep | head -8 || true
echo TRAINEND; ls -l "$T"; tail -15 "$T" 2>/dev/null
echo PGOFILES; find "$R/output/model/pgo" -name '*.gcda' 2>/dev/null | wc -l
