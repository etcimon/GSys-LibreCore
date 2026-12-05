echo pos;grep '\[cycprog\]' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12r2-800/output/run-hyp8.log|tail -1
echo tail;tail -35 /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12r2-800/output/uart0.log|sed -e 's/\r//g'
