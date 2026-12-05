tag=hyp8-bootwitness-camref-openwrtblshzmini64-500
echo pos;grep '\[cycprog\]' /opt/testharness/runs/$tag/output/run-hyp8.log|tail -1
echo key;grep -E 'Unpacking initramfs|Freeing initrd|Run /|clockevents|clk: Disabling|sh:|can.t access tty|job control|/ #' /opt/testharness/runs/$tag/output/uart.txt 2>/dev/null|tail -20
echo tail;tail -20 /opt/testharness/runs/$tag/output/uart.txt 2>/dev/null|sed -e 's/\r//g'
echo errors;tail -50 /opt/testharness/runs/$tag/output/run-hyp8.log|grep -E 'FAILED|%Error|panic|Oops|BUG'|tail -5
