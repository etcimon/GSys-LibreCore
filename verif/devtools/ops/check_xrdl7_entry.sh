echo -n pos' ';grep '\[cycprog\]' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrdl7-800/output/run-hyp8.log 2>/dev/null|tail -1|sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*last_pc=\([0-9a-f]*\).*/\1 \2 \3/p'
grep -a -E 'Linux version|Kernel command line|Kernel panic|Oops|BUG:' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrdl7-800/output/uart.txt 2>/dev/null | head -6
