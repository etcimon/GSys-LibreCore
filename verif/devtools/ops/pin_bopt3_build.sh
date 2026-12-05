set -x
for p in $(pgrep -f 'hyp8-integ-poshead-camref2-storamic-bopt3' || true); do taskset -pc 5,11 $p 2>/dev/null || true; done
ps auxww | grep -E 'hyp8-integ-poshead-camref2-storamic-bopt3' | grep -v grep | head -10 || true
ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt3/output 2>/dev/null | head || true
cat /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt3/output/results.json 2>/dev/null || true
