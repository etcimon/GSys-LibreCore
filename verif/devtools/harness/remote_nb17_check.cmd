echo '--- postfinal scripts/processes ---'
ls -l /opt/testharness/runs/netboot17-xgmii-postfinal.sh /opt/testharness/runs/netboot18-pcs-postfinal.sh 2>&1
ps -eo pid,etime,cmd | grep -E 'netboot17-xgmii-postfinal|netboot18-pcs-postfinal' | grep -v grep
echo '--- nb17 postfinal log ---'
cat /opt/testharness/runs/netboot17-xgmii-postfinal.log 2>/dev/null | tail -80
echo '--- nb17 inputs/model ---'
ls -l /opt/testharness/runs/hyp8-net-netboot17-xgmii-pgo-build/output/model/Variane_testharness 2>&1
ls -l /opt/testharness/runs/hyp8-net-netboot17-xgmii-pgo-build/output/inputs 2>/dev/null | head
echo '--- existing witness runs ---'
ls -d /opt/testharness/runs/hyp8-net-netboot17-xgmii-hyp8* 2>/dev/null | head -10
