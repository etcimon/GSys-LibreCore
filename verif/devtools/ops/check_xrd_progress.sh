date -u +%FT%TZ
echo xrd
grep '\[cycprog\]' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrd64-800/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*last_pc=\([0-9a-f]*\).*/cyc=\1 ret=\2 pc=\3/p'
grep -a -E 'Linux version|Kernel command line|Memory:|SLUB:|Initmem|initrd|Kernel panic|Oops|BUG:' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrd64-800/output/uart.txt 2>/dev/null | head -25
echo tail
tail -8 /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrd64-800/output/uart.txt 2>/dev/null | sed '/^$/d'
echo exact
tail -3 /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt5-2500/output/exactness.log 2>/dev/null
echo canonical
grep '\[cycprog\]' /opt/testharness/runs/hyp8-bootwitness-camref-canonical2500r/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*/cyc=\1 ret=\2/p'
