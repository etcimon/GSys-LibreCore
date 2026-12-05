for t in mc-casack2-l3-t1:mc_l3_stride_scan mc-casack2-l2hot-t1:mini_l2_hot_scan; do T=${t%%:*}; n=${t##*:}; f=/opt/testharness/runs/$T/output/$n.log
echo "=================== $n"
s=$(grep -n "^\[hang\] cyc=.*gen_core\[0\]" $f | head -1 | cut -d: -f1); echo "first core0 hang line $s"
sed -n "$s,$((s+4))p" $f | cut -c1-330
sed -n "$s,$((s+150))p" $f | grep -E "^\[hang\] (LSU|LU req|D\$|CSR|FE:|IQF|I\$|SB head)" | head -8 | cut -c1-600
grep -E "^\[(l2|coh|xbar-a.|dcache)-stall\]" $f | head -6 | cut -c1-300
done
