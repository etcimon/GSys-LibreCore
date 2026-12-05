tag=hyp8-bootwitness-camref-canonical2500r
echo pos;grep '\[cycprog\]' /opt/testharness/runs/$tag/output/run-hyp8.log 2>/dev/null|tail -1
echo uarttail;tail -60 /opt/testharness/runs/$tag/output/uart.txt 2>/dev/null|sed -e 's/\r//g'
echo key;grep -aE 'Freeing initrd|Run /init|random|entropy|clk: Disabling|procd|press Enter|Kernel panic|Oops|BUG' /opt/testharness/runs/$tag/output/uart.txt 2>/dev/null|tail -30
