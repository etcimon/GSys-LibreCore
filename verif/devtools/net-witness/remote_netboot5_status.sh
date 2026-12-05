echo POST; cat /opt/testharness/runs/netboot5-postbuild.log 2>/dev/null || true
echo LOOP; cat /opt/testharness/runs/hyp8-net-netboot5-loopback/output/run.log 2>/dev/null | grep -aE 'SUCCESS|FAILED|TERMINATED|INFO' | tail -10 || true
echo LINUX; ls -l /opt/testharness/runs/hyp8-net-netboot5-linuxboot/output/run-hyp8.log 2>/dev/null || true; cat /opt/testharness/runs/hyp8-net-netboot5-linuxboot/output/witness.pid 2>/dev/null || true
echo RESULT; cat /opt/testharness/runs/hyp8-net-netboot5-pgo-build/output/result.json 2>/dev/null | grep -E 'status|build' | head -8 || true
