tail -8 /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12-800/output/uart.txt 2>/dev/null
grep '\[cycprog\]' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12-800/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*last_pc=\([0-9a-f]*\).*/cyc=\1 ret=\2 pc=\3/p'
