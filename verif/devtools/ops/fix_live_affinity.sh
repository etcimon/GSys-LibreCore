set -x
taskset -pc 0,6 216539 || true
taskset -pc 1,7 1178074 || true
taskset -pc 2,8 1033944 || true
taskset -pc 3,9 1299106 || true
for p in 1316988 1316997 1333370; do taskset -pc 4,5,10,11 $p 2>/dev/null || true; done
for p in $(pgrep -f 'hyp8-integ-poshead-camref2-storamic-bopt2/output/model/pgo' || true); do taskset -pc 4,5,10,11 $p 2>/dev/null || true; done
echo FINAL
for p in 216539 1178074 1033944 1299106 1316997 1333370; do taskset -pc $p 2>/dev/null || true; done
