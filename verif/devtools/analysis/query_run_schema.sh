python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
print(db.execute('pragma table_info(run)').fetchall())
for tag in ['hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-openwrtinitblj12-800','hyp8-bootwitness-camref-openwrtblshzmini64-500']:
 print(tag,db.execute('select * from run where tag=? and test=?',(tag,'boot')).fetchone())
PY
