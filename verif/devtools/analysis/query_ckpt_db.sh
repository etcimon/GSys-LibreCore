python3 - <<'PY'
import sqlite3
p='/opt/testharness/tracedb/hyp8-trace.sqlite';db=sqlite3.connect(p)
rows=db.execute("select tag,last_cycle,verdict from run where tag like '%storamic%' order by rowid desc limit 80").fetchall()
for x in rows:print(*x)
print('count',len(rows))
PY
