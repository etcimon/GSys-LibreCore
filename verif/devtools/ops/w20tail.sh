echo W20_BEGIN
wc -c /opt/testharness/runs/hyp8-netwitness-netbootw20quietstrict/output/run-hyp8.log /opt/testharness/runs/hyp8-netwitness-netbootw20quietstrict/output/uart.txt
echo run; tail -c 5000 /opt/testharness/runs/hyp8-netwitness-netbootw20quietstrict/output/run-hyp8.log | tail -20
echo uart; cat /opt/testharness/runs/hyp8-netwitness-netbootw20quietstrict/output/uart.txt
echo W20_END
