grep '\[cycprog\]' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12r2-800/output/run-hyp8.log 2>/dev/null | tail -1
echo uart
tail -20 /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12r2-800/output/uart.txt 2>/dev/null | sed '/^$/d' | tail -10
echo errors
grep -a -E 'Kernel panic|Oops|BUG:|not syncing|%Error' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12r2-800/output/run-hyp8.log /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12r2-800/output/uart.txt 2>/dev/null | tail -5 || true
