grep -a 'BUILD OK' /opt/testharness/runs/hyp8-net-netboot5-pgo-build/output/build-harness.log 2>/dev/null | tail -3 || echo no-buildok-nb5
ls -l /opt/testharness/runs/hyp8-net-netboot5-pgo-build/output/model/Variane_testharness 2>/dev/null || echo no-model-nb5
cat /opt/testharness/runs/hyp8-net-netboot5-pgo-build/output/results.json 2>/dev/null | tail -20 || true
