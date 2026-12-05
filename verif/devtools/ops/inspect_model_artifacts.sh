find /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt/output/model -maxdepth 1 -type f -printf '%f %s\n' 2>/dev/null | sort | sed -n '1,80p'
echo PGOFILES
find /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt/output/model/pgo -maxdepth 1 -type f 2>/dev/null | wc -l
