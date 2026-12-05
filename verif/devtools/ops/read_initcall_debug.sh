U=/opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxsstc12-800/output/uart.txt
grep -E 'calling .*initcall|initcall .* returned' "$U"|tail -160
