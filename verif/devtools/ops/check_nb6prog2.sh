base=/opt/testharness/runs/hyp8-net-netboot6-pgo-build/output
echo STAT; ls -l $base/model/Variane_testharness 2>/dev/null || echo no-model
echo PROC; ps -eo pid,etime,args | grep -E 'hyp8-net-netboot6-pgo-build/output/model|run_hyp8_integration' | grep -v grep | head -4
echo BUILDERR; grep -c '^%Error' $base/build-harness.log 2>/dev/null || true; tail -4 $base/build-harness.log 2>/dev/null
echo POST; cat /opt/testharness/runs/netboot6-postbuild.log 2>/dev/null
