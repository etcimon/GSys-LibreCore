L=/opt/testharness/runs/mc-lrscfix-cas-t1/output/zacas_amocas_d.log
grep -n "^\[hang\] cyc=" $L | head -3
awk '/^\[hang\] cyc=/{n++} n==1 && /^\[hang\]/' $L | cut -c1-330 | head -24
echo "--- xbar/assert ---"; grep -E "xbar-a|%Error|r_owed" $L | head -5 | cut -c1-250
