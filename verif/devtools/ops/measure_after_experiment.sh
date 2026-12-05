date -u +%FT%TZ
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-openwrtinitblj12-800 hyp8-bootwitness-camref-storamicbopt2500 hyp8-bootwitness-camref-storamicbopt2-2500; do echo -n "$t "; grep '\[cycprog\]' /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*/cyc=\1 ret=\2/p'; done
echo affinity
for p in 216539 1033944 1178074 1299106 1342810; do echo -n "$p "; taskset -pc $p 2>/dev/null | sed 's/.*list: //'; echo -n state:; awk '/^State:/{print $2}' /proc/$p/status 2>/dev/null; done
echo bopt3build
tail -12 /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt3/output/build-harness.log 2>/dev/null || true
ls /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt3/output/lint-*.log 2>/dev/null || true
