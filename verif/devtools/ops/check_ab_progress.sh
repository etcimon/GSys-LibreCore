date -u +%FT%TZ
echo state $(cat /opt/testharness/runs/hyp8-storamic-ab-bopt5/output/state.txt 2>/dev/null)
grep '\[cycprog\]' /opt/testharness/runs/hyp8-storamic-ab-bopt5/output/bopt5.r1.log 2>/dev/null | tail -2 || true
ls -l /opt/testharness/runs/hyp8-storamic-ab-bopt5/output/bopt5.r1.time 2>/dev/null || true
echo positions
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-storamicbopt2-2500 hyp8-bootwitness-camref-openwrtinitblj12r2-800; do echo -n "$t "; grep '\[cycprog\]' /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*/\1 \2/p'; done
