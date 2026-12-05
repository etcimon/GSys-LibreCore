python3 - <<'PY'
import sqlite3,collections
c=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
t='hyp8-bootwitness-camref-canonical2500r'
print(c.execute('select name from sqlite_master where type="table"').fetchall())
for tn in ['pc_sample','pc_samples','event','events']:
 try:
  print(tn,c.execute(f'pragma table_info({tn})').fetchall()[:5])
 except Exception as e: pass
PY
