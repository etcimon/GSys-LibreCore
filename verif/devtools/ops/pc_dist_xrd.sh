python3 - <<'PY'
import sqlite3
p='/opt/testharness/tracedb/hyp8-trace.sqlite';db=sqlite3.connect(p)
print(db.execute("select name,sql from sqlite_master where type='table' and sql like '%pc%' limit 3").fetchall())
for t in db.execute("select name from sqlite_master where type='table'").fetchall():
 n=t[0]
 if 'pc' in n or 'sample' in n:
  print(n,db.execute('pragma table_info('+n+')').fetchall()[:8])
PY
