python3 - <<'PY'
import sqlite3, os
p='/opt/testharness/tracedb/hyp8-trace.sqlite'
print('db exists',os.path.exists(p),'size',os.path.getsize(p) if os.path.exists(p) else 0)
if os.path.exists(p):
 db=sqlite3.connect(p)
 print('runs',db.execute('select count(*) from run').fetchone()[0],'events',db.execute('select count(*) from event').fetchone()[0])
 for r in db.execute("select id,tag,test,kind,verdict,last_cycle,log_bytes,ingested_utc from run where tag like '%zicclsm%' order by id"):
  print('|'.join(map(str,r)))
 print('latest')
 for r in db.execute("select id,tag,test,kind,verdict,last_cycle,ingested_utc from run order by id desc limit 12"):
  print('|'.join(map(str,r)))
PY
