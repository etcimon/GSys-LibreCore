du -sm /opt/testharness/runs/hyp8-net-netboot5-pgo-build/output/source 2>/dev/null || true
df -m /opt/testharness | tail -1
ls /opt/testharness/runs/hyp8-net-netboot5-pgo-build/output/model/Variane_testharness 2>&1 || true
tail -5 /opt/testharness/runs/hyp8-net-netboot5-pgo-build/output/build-harness.log 2>/dev/null || true
