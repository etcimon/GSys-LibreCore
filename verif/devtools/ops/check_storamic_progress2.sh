echo WITNESS
python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-bootwitness-camref-storamicbopt2500 2>/dev/null | tail -2 || true
tail -5 /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2500/output/run-hyp8.log 2>/dev/null || true
wc -c /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2500/output/uart.txt 2>/dev/null || true
echo FLOWPROC
ps auxww | grep -E 'hyp8-storamic-scalar-bopt-flow|flow.elf' | grep -v grep || true
stat -c 'flowlog size=%s mtime=%y' /opt/testharness/runs/hyp8-storamic-scalar-bopt-flow/output/flow.log 2>/dev/null || true
tail -8 /opt/testharness/runs/hyp8-storamic-scalar-bopt-flow/output/flow.log 2>/dev/null || true
echo CANON
python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for row in db.execute("select tag,verdict,last_cycle from run where tag in ('hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-openwrtinitblj12-800','hyp8-bootwitness-camref-openwrtblshzmini64-500','hyp8-bootwitness-camref-storamicbopt2500') order by tag"):
 print(row)
PY
