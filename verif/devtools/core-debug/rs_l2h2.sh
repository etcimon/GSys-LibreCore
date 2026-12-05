f=/opt/testharness/runs/mc-l2hot-bigbudget/output/mini_l2_hot_scan.log
grep -E "^\[cycprog\]" $f | tail -8 | cut -c1-160
grep -E "\[hang\] cyc|SB head" $f | head -6 | cut -c1-250
g=/opt/testharness/runs/mc-coverage-t2/output/mini_l2_hot_scan.log
grep -E "stall-census\] final" $g | head -4 | cut -c1-200
grep -E "mc_cache|mc_hub|ret=" $g | tail -5 | cut -c1-220
