set -eu
echo WATCH
cat /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2500/output/watch.log 2>/dev/null | tail -20 || true
cat /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2500/output/witness.json 2>/dev/null || echo no-witness-json
echo PROCS
ps auxww | grep -E 'storamicbopt2500|hyp8-storamic-scalar-bopt-boot' | grep -v grep | sed -n '1,12p' || true
echo WITNESS_LOG
tail -40 /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2500/output/run-hyp8.log 2>/dev/null || echo no-run-log
echo DIRECTED
find /opt/testharness/runs/hyp8-storamic-scalar-bopt-boot/output -maxdepth 1 -type f -printf '%f %s\n' 2>/dev/null | sort | head -30 || true
tail -40 /opt/testharness/runs/hyp8-storamic-scalar-bopt-boot/output/run_hyp8_storamic_ckpt.log 2>/dev/null || true
tail -30 /opt/testharness/runs/hyp8-storamic-scalar-bopt-boot/output/boot.log 2>/dev/null || true
