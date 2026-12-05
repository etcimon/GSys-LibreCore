echo pos;grep '\[cycprog\]' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrd64-800/output/run-hyp8.log 2>/dev/null|tail -1
echo key;grep -a -E 'Trying to unpack|Unpacking initramfs|Freeing initrd|ttyS0|sdhci|clk: Disabling|Run /init|Please press Enter|procd|Kernel panic|Oops|BUG:' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrd64-800/output/uart.txt 2>/dev/null|tail -20
echo tail;tail -15 /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrd64-800/output/uart.txt 2>/dev/null
