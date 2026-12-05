echo -n xrd' ';grep '\[cycprog\]' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrd64-800/output/run-hyp8.log 2>/dev/null|tail -1|sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*last_pc=\([0-9a-f]*\).*/\1 \2 \3/p'
grep -a -E 'Unpacking initramfs|Freeing initrd|clk: Disabling|Run /init|Please press Enter|procd|Kernel panic|Oops|BUG:' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrd64-800/output/uart.txt 2>/dev/null|tail -8
echo -n canon' ';grep '\[cycprog\]' /opt/testharness/runs/hyp8-bootwitness-camref-canonical2500r/output/run-hyp8.log 2>/dev/null|tail -1|sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*/\1 \2/p'
tail -1 /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt5-2500/output/exactness.log 2>/dev/null
