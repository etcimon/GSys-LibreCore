pkill -f watch-storamic-flow.py 2>/dev/null || true
echo watcher-stopped
cat /opt/testharness/runs/watch-storamic-flow.log 2>/dev/null || true
python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
print(db.execute("select tag,test,verdict,last_cycle from run where tag='hyp8-storamic-scalar-bopt-flow'").fetchall())
PY
