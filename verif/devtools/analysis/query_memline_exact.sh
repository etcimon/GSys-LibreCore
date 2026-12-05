python3 - <<'PY'
import sqlite3
p='/opt/testharness/tracedb/hyp8-trace.sqlite';db=sqlite3.connect(p)
for tag in ['hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-storamicbopt2-2500']:
 row=db.execute('select id,last_cycle from run where tag=?',(tag,)).fetchone()
 print(tag,'dbpos',row)
 if row:
  rid=row[0]
  for key in ['Linux version','Memory: 235848K','SLUB:']:
   r=db.execute('select cycle,text from uart where run_id=? and text like ? order by line_no limit 1',(rid,'%'+key+'%')).fetchone()
   print(key,r)
PY
