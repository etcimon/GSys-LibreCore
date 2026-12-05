grep -l "l3_hit=[1-9]" /opt/testharness/runs/*/output/*.log 2>/dev/null | head -10
echo ---
for f in $(ls -t /opt/testharness/runs/*/output/mc_l3_stride_scan.log /opt/testharness/runs/*/output/mc_pmu_l3.log 2>/dev/null | head -8); do echo "== $f $(stat -c %y $f | cut -c1-16)"; grep -hE "mc_cache\]|SUCCESS|FAILED|\[hang\] cyc" $f | head -3 | cut -c1-220; done
