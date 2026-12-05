echo SIZES_BEGIN
for t in netbootw17diag netbootw18full netbootw19faststrict netbootw20quietstrict; do
 d=/opt/testharness/runs/hyp8-netwitness-$t/output
 echo $t
 stat -c '%n %s %y' $d/run-hyp8.log $d/uart.txt 2>&1
done
echo SIZES_END
