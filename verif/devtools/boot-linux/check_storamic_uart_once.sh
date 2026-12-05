python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-bootwitness-camref-storamicbopt2500 2>/dev/null | tail -2 || true
echo UART
wc -c /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2500/output/uart.txt 2>/dev/null || true
cat /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2500/output/uart.txt 2>/dev/null | head -30 || true
echo TAIL
tail -8 /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2500/output/run-hyp8.log 2>/dev/null || true
