python3 - <<'PY'
import sqlite3,re
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for tag in ['hyp8-osbi-scalar-r127m','hyp8-bootwitness-camref-canonical2500r']:
 rid=db.execute('select id from run where tag=?',(tag,)).fetchone()[0]
 print(tag,'rid',rid)
 print(db.execute("select class,etype,count(*) from event where run_id=? group by class,etype order by count(*) desc limit 8",(rid,)).fetchall())
 print(db.execute("select cycle,pc,aux,detail,raw from event where run_id=? and cycle in (50000000,100000000,500000000,1000000000) limit 8",(rid,)).fetchall())
PY
