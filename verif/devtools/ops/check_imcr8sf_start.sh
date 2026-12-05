tag=hyp8-bootwitness-camref-openwrtinitxrdzfast0imcr8sf-800
echo pos;grep '\[cycprog\]' /opt/testharness/runs/$tag/output/run-hyp8.log 2>/dev/null|tail -1
echo uart;tail -20 /opt/testharness/runs/$tag/output/uart.txt 2>/dev/null|sed -e 's/\r//g'
echo errors;tail -80 /opt/testharness/runs/$tag/output/run-hyp8.log 2>/dev/null|grep -E 'FAILED|%Error|panic|Oops|BUG'|tail -5
