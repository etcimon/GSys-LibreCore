base=/opt/testharness/runs/hyp8-net-netboot6-pgo-build/output
echo MODEL; ls -l $base/model/Variane_testharness 2>/dev/null || echo no-model
echo MAKE; ps -eo pid,etime,args | grep 'make -C /opt/testharness/runs/hyp8-net-netboot6-pgo-build/output/model' | grep -v grep | head -3 || true
echo RUNNER; ps -p 2483004 -o pid,etime,args --no-headers 2>/dev/null || echo runner-done
echo BUILDRC; grep -E 'BUILD OK|build_complete|%Error' $base/build-harness.log 2>/dev/null | tail -10
echo RESULT; cat $base/results.json 2>/dev/null | tail -30
