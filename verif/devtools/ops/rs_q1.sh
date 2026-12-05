python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite mc-lrscfix-cas-t1 mc-lrscfix-amo-t1 2>&1 | tail -3
python3 - <<'PY'
import sqlite3
c=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
cols=[r[1] for r in c.execute("pragma table_info(run)")]; print(cols)
tc=[x for x in cols if x in('test','name','test_name')][0]
for r in c.execute(f"select * from run where {tc} like '%amocas%' or {tc} like 'zacas%' order by rowid"): print(r)
PY
