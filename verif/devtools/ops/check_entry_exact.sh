date -u +%FT%TZ
echo initr2
grep '\[cycprog\]' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12r2-800/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*last_pc=\([0-9a-f]*\).*/cyc=\1 ret=\2 pc=\3/p'
grep -a -E 'Linux version|Kernel command line|Memory:|Kernel panic|Oops|BUG:' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12r2-800/output/uart.txt 2>/dev/null | head -8
tail -5 /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12r2-800/output/uart.txt 2>/dev/null | sed '/^$/d'
echo exactness
cat /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt5-2500/output/exactness.log 2>/dev/null | tail -6
echo positions
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-storamicbopt5-2500; do echo -n "$t "; grep '\[cycprog\]' /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*/cyc=\1 ret=\2/p'; done
