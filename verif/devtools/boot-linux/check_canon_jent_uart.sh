grep -a -i -E 'jitter|random|entropy|sha3|crypto' /opt/testharness/runs/hyp8-bootwitness-camref-canonical2500r/output/uart.txt 2>/dev/null | tail -40
echo pos;grep '\[cycprog\]' /opt/testharness/runs/hyp8-bootwitness-camref-canonical2500r/output/run-hyp8.log 2>/dev/null|tail -1
