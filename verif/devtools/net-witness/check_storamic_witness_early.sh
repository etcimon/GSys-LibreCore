echo CYCLOG
tail -30 /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2500/output/run-hyp8.log 2>/dev/null || true
echo UART
wc -c /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2500/output/uart.txt 2>/dev/null || true
cat /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2500/output/uart.txt 2>/dev/null | tail -40 || true
echo PROC
ps -o pid,etime,pcpu,stat,cmd -p 1299106 2>/dev/null || true
echo FLOW
find /opt/testharness/runs/hyp8-storamic-scalar-bopt-flow/output -maxdepth 1 -type f -printf '%f %s\n' 2>/dev/null | sort | head -20 || true
tail -20 /opt/testharness/runs/hyp8-storamic-scalar-bopt-flow/output/flow.log 2>/dev/null || true
