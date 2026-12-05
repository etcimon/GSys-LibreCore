python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite');tag='hyp8-bootwitness-camref-openwrtinitblj12-800'
rid=db.execute('select id from run where tag=?',(tag,)).fetchone()[0]
rows=db.execute('select cycle,text from uart where run_id=? and cycle>=85000000 order by cycle limit 180',(rid,)).fetchall()
last=None
for c,t in rows:
 if c!=last:print(c,t[:150]);last=c
PY
