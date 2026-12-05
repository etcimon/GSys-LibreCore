grep -h "mc_cache\]" /opt/testharness/runs/mc-coverage-t2/output/mini_l2_hot_scan.log /opt/testharness/runs/mc-smode-c4/output/mc_smode_parallel.log | cut -c1-400
f=/opt/testharness/runs/mc-coverage-t1/output/mc_l3_stride_scan.log; wc -l $f; grep -E "\[hang\] cyc|SB head|stall-census\] final" $f | head -4 | cut -c1-250; tail -3 $f | cut -c1-200
