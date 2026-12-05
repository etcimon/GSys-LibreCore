sleep 75
date -u +%FT%TZ
echo UART_TAIL
tail -30 /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12-800/output/uart.txt 2>/dev/null || true
echo CYC
grep '\[cycprog\]' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12-800/output/run-hyp8.log 2>/dev/null | tail -4
echo INGEST
python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-bootwitness-camref-openwrtinitblj12-800 2>&1 | tail -5
