base=/opt/testharness/runs/hyp8-net-netboot6-pgo-build/output
echo WIDTHCOMMANDS; grep -o -- '-GNetDataWidth=[^" ]*' $base/command-*.json 2>/dev/null | sort | uniq -c
echo BUILDJSON; cat $base/command-build.json 2>/dev/null | grep -o -- '-GNetDataWidth=[^" ]*' | head -5
echo PARAMS; grep -R -n 'NetDataWidth' $base/source/build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/tb/g6lc_testharness.sv 2>/dev/null | head -8
echo LINUX; ps -p 2494944 -o pid,etime,args --no-headers 2>/dev/null || echo linux-not-running
echo LINUXLOG; tail -5 /opt/testharness/runs/hyp8-net-netboot6-linuxboot/output/run-hyp8.log 2>/dev/null || true
