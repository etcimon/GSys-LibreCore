base=/opt/testharness/runs/hyp8-net-netboot6-pgo-build/output
echo MODEL; ls -l $base/model/Variane_testharness 2>/dev/null || echo no-model
echo BUILD; tail -8 $base/build-harness.log 2>/dev/null
echo POST; cat /opt/testharness/runs/netboot6-postbuild.log 2>/dev/null
echo LOOP; tail -20 /opt/testharness/runs/hyp8-net-netboot6-loopback/output/run.log 2>/dev/null || true
