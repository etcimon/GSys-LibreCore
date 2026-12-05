tag=hyp8-bootwitness-camref-openwrtinitxrdzfast0imc-800
echo pos;grep '\[cycprog\]' /opt/testharness/runs/$tag/output/run-hyp8.log 2>/dev/null|tail -1
echo uart;tail -30 /opt/testharness/runs/$tag/output/uart.txt 2>/dev/null|sed -e 's/\r//g'
echo errors;tail -80 /opt/testharness/runs/$tag/output/run-hyp8.log 2>/dev/null|grep -E 'FAILED|%Error|panic|Oops|BUG'|tail -5
echo witness;cat /opt/testharness/runs/$tag/output/witness.json 2>/dev/null|grep -E 'pid|elfSha'
