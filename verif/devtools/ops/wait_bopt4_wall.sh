sleep 180
date -u +%FT%TZ
for f in /opt/testharness/runs/hyp8-storamic-ab-bopt4/output/*.time; do echo ===$(basename $f); cat "$f"; done 2>/dev/null
ps auxww | grep 'max-cycles=2000000' | grep -v grep | sed -n '1,4p'
echo state $(cat /opt/testharness/runs/hyp8-storamic-ab-bopt4/output/state.txt 2>/dev/null)
echo witnesses
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-openwrtinitblj12-800 hyp8-bootwitness-camref-storamicbopt2-2500; do echo -n "$t "; grep '\[cycprog\]' /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*/cyc=\1 ret=\2/p'; done
tail -4 /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12-800/output/uart.txt 2>/dev/null
