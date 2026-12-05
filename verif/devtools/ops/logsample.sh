echo LOGS_BEGIN
echo runhex
tail -c 3000 /opt/testharness/runs/hyp8-netwitness-netbootw20quietstrict/output/run-hyp8.log | od -An -tx1c | tail -30
echo uarthex
od -An -tx1c /opt/testharness/runs/hyp8-netwitness-netbootw20quietstrict/output/uart.txt
echo LOGS_END
