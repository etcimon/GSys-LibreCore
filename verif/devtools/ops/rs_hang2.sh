f=/opt/testharness/runs/mc-casack2-l3-t1/output/mc_l3_stride_scan.log
s=$(grep -n "^\[hang\] cyc=.*gen_core\[0\]" $f | head -1 | cut -d: -f1)
sed -n "$((s)),$((s+130))p" $f | grep -v "^\[hang\] SBX slot=\(1[1-9]\|[2-6][0-9]\)" | cut -c1-420
