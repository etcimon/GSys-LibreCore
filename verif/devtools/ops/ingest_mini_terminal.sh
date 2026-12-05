python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-bootwitness-camref-openwrtblshzmini64-500 2>&1 | tail -8
python3 - <<'PY'
import sqlite3
c=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for row in c.execute("select run_tag,verdict,max(cycle) from events group by run_tag having run_tag='hyp8-bootwitness-camref-openwrtblshzmini64-500'"):
 print(row)
PY
