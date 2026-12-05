date -u +%FT%TZ
echo bopt4
echo objs $(ls /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/*.o 2>/dev/null | wc -l)
ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/Variane_testharness 2>/dev/null || true
tail -8 /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/build-harness.log 2>/dev/null || true
echo active
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-openwrtinitblj12-800 hyp8-bootwitness-camref-storamicbopt2-2500; do echo -n "$t "; grep '\[cycprog\]' /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*last_pc=\([0-9a-f]*\).*/cyc=\1 ret=\2 pc=\3/p'; done
echo initlines
tail -8 /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12-800/output/uart.txt 2>/dev/null
