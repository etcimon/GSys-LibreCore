python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
print([x[0] for x in db.execute("select name from sqlite_master where type='table'")])
for n in [x[0] for x in db.execute("select name from sqlite_master where type='table'")]:
 if 'uart' in n:print(n,db.execute('pragma table_info('+n+')').fetchall())
PY
