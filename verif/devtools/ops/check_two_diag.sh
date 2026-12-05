date -u +%FT%TZ
for t in hyp8-bootwitness-camref-openwrtinitxrd64-800 hyp8-bootwitness-camref-openwrtinitxrdl7-800 hyp8-bootwitness-camref-canonical2500r; do echo -n "$t ";grep '\[cycprog\]' /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null|tail -1|sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*last_pc=\([0-9a-f]*\).*/\1 \2 \3/p';done
echo xrdl7log
grep -a -E 'tohost_addr|preload|OpenSBI|Linux version|Kernel panic|Oops|BUG:|%Error' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrdl7-800/output/run-hyp8.log /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrdl7-800/output/uart.txt 2>/dev/null | head -15
echo xrdmile
grep -a -E 'workingset|squashfs|jffs2|io scheduler|Serial:|ttyS0|clk: Disabling|Run /init|Kernel panic|Oops|BUG:' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrd64-800/output/uart.txt 2>/dev/null | head -20
