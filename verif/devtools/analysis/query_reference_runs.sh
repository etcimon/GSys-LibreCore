python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
rows=db.execute("select tag,last_cycle,verdict,count(*) from run r join pc_sample p on p.run_id=r.id group by r.id having count(*)>10 order by last_cycle desc limit 30").fetchall()
for x in rows:print(x)
PY
