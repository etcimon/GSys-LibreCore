base=/opt/testharness/runs/hyp8-net-netboot6-pgo-build/output
echo STAT; ls -l $base/model/Variane_testharness 2>/dev/null || echo no-model
echo MAKE; ps -eo pid,etime,args | grep 'hyp8-net-netboot6-pgo-build/output/model' | grep -v grep | head -3
echo POST; cat /opt/testharness/runs/netboot6-postbuild.log 2>/dev/null
