python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-bootwitness-camref-storamicbopt5-2500 2>&1 | tail -2
PID=$(python3 - <<'PY'
import json
print(json.load(open('/opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt5-2500/output/witness.json'))['pid'])
PY
)
echo pid=$PID
kill -STOP "$PID" 2>/dev/null || true
ps -o pid,stat,psr,%cpu,rss,etime,args -p "$PID" | head -3
python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
print('db',db.execute("select last_cycle,verdict from run where tag='hyp8-bootwitness-camref-storamicbopt5-2500'").fetchone())
PY
