date -u +%FT%TZ
echo pos
grep '\[cycprog\]' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrd64-800/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*last_pc=\([0-9a-f]*\).*/cyc=\1 ret=\2 pc=\3/p'
echo key
grep -a -E 'Kernel command line|Memory:|SLUB:|Initmem|initrd|Unpacking initramfs|Freeing initrd|workingset|clk: Disabling|Run /init|random: crng|Kernel panic|Oops|BUG:' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrd64-800/output/uart.txt 2>/dev/null | head -50
echo tail
tail -14 /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrd64-800/output/uart.txt 2>/dev/null | sed '/^$/d'
echo canonical
grep '\[cycprog\]' /opt/testharness/runs/hyp8-bootwitness-camref-canonical2500r/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*/cyc=\1 ret=\2/p'
echo bopt5exact
tail -2 /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt5-2500/output/exactness.log 2>/dev/null
