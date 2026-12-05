date -u +%FT%TZ
echo AB_TIMES
for f in /opt/testharness/runs/hyp8-storamic-ab-bopt4/output/*.time; do echo ===$(basename "$f"); cat "$f"; done 2>/dev/null
echo AB_STATE
cat /opt/testharness/runs/hyp8-storamic-ab-bopt4/output/state.txt 2>/dev/null || true
echo AB_PROCS
ps auxww | grep 'max-cycles=2000000' | grep -v grep | sed -n '1,5p'
echo AB_SUMMARY
cat /opt/testharness/runs/hyp8-storamic-ab-bopt4/output/summary.json 2>/dev/null || true
echo WITNESSES
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-openwrtinitblj12-800 hyp8-bootwitness-camref-storamicbopt2-2500; do echo ===$t; grep '\[cycprog\]' /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*last_pc=\([0-9a-f]*\).*/cyc=\1 ret=\2 pc=\3/p'; tail -5 /opt/testharness/runs/$t/output/uart.txt 2>/dev/null; done
