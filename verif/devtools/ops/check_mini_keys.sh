tag=hyp8-bootwitness-camref-openwrtblshzmini64-500
echo keylines;grep -aE 'Unpacking initramfs|Freeing initrd|clk: Disabling|Run /init|Freeing unused|job control|press Enter|#|Kernel panic|Oops|BUG' /opt/testharness/runs/$tag/output/uart.txt 2>/dev/null|tail -30
echo uart_size;wc -c /opt/testharness/runs/$tag/output/uart.txt 2>/dev/null
echo pos;grep '\[cycprog\]' /opt/testharness/runs/$tag/output/run-hyp8.log|tail -1
