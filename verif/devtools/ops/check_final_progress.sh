echo NB5PROC; p=$(cat /opt/testharness/runs/hyp8-net-netboot5-linuxboot/output/witness.pid 2>/dev/null); ps -p $p -o pid,etime,pcpu,args --no-headers 2>/dev/null || echo not-running
echo NB5LOG; ls -l /opt/testharness/runs/hyp8-net-netboot5-linuxboot/output/run-hyp8.log 2>/dev/null; tail -5 /opt/testharness/runs/hyp8-net-netboot5-linuxboot/output/run-hyp8.log 2>/dev/null
echo NB6BUILD; grep -a 'BUILD OK' /opt/testharness/runs/hyp8-net-netboot6-pgo-build/output/build-harness.log 2>/dev/null | tail -1 || echo building
echo NB6POST; cat /opt/testharness/runs/netboot6-postfinal.log 2>/dev/null || true
