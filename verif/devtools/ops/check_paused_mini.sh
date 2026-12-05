tag=hyp8-bootwitness-camref-openwrtblshzmini64-500
echo ===$tag
grep '\[cycprog\]' /opt/testharness/runs/$tag/output/run-hyp8.log|tail -1
echo cmdline;grep -m1 'Kernel command line' /opt/testharness/runs/$tag/output/uart.txt 2>/dev/null|cut -c1-1200
echo resv;grep -m8 'reserved mem' /opt/testharness/runs/$tag/output/uart.txt 2>/dev/null
echo tail;tail -24 /opt/testharness/runs/$tag/output/uart.txt 2>/dev/null|sed -e 's/\r//g'
