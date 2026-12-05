grep -a -E 'Kernel command line|Memory:|SLUB:|cma|reserved|Kernel panic|Oops|BUG:' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12r2-800/output/uart.txt 2>/dev/null | head -25
echo pos
grep '\[cycprog\]' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12r2-800/output/run-hyp8.log 2>/dev/null | tail -1
