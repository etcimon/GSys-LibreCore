echo HOST=$(hostname)
echo '--- processes ---'
ps -eo pid,pcpu,etime,cmd | grep -E 'netboot17|netboot18|netprobe|run-hyp8' | grep -v grep | head -30
echo '--- netboot17 tree ---'
find /opt/testharness/runs/hyp8-net-netboot17-xgmii-pgo-build -maxdepth 2 -type f 2>/dev/null | wc -l
ls -la /opt/testharness/runs/hyp8-net-netboot17-xgmii-pgo-build 2>/dev/null | head -20
echo '--- netboot17 logs ---'
for f in /opt/testharness/runs/hyp8-net-netboot17-xgmii-pgo-build/output/*.log /opt/testharness/runs/hyp8-net-netboot17-xgmii-pgo-build/*.log; do [ -f "$f" ] && echo "### $f" && tail -12 "$f"; done 2>/dev/null | tail -100
echo '--- netboot17 progress markers ---'
grep -R -m2 -E 'BUILD OK|%Error|FINAL|phase|objs' /opt/testharness/runs/hyp8-net-netboot17-xgmii-pgo-build 2>/dev/null | tail -40
echo '--- netboot18 postfinal ---'
tail -30 /opt/testharness/runs/netboot18-pcs-postfinal.log 2>/dev/null
echo '--- netboot18 tree ---'
find /opt/testharness/runs/hyp8-net-netboot18-pcs-pgo-build -maxdepth 2 -type f 2>/dev/null | wc -l
echo '--- netprobe tail ---'
tail -c 2000 /opt/testharness/runs/hyp8-net-netboot10-netprobe/output/run-hyp8.log 2>/dev/null | tr -d '\000' | tail -30
