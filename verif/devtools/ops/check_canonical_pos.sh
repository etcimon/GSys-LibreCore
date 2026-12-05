R=/opt/testharness/runs/hyp8-bootwitness-camref-canonical2500r/output
python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-bootwitness-camref-canonical2500r >/dev/null 2>&1
grep '\[cycprog\]' "$R/run-hyp8.log"|tail -1
tail -25 "$R/uart.txt"
