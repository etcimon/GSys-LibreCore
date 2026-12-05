python3 - <<'PY'
import sqlite3, collections
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for tag in ['hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-openwrtinitblj12-800','hyp8-bootwitness-camref-openwrtblshzmini64-500']:
 print('\nTAG',tag)
 r=db.execute('select id,last_cycle,verdict from run where tag=? and test=? order by id desc limit 1',(tag,'boot')).fetchone()
 print('run',r)
 if not r: continue
 rid,last,verdict=r
 print('uart_tail')
 for x in db.execute('select line_no,substr(text,1,150) from uart where run_id=? order by line_no desc limit 8',(rid,)).fetchall()[::-1]: print(' ',x)
 rows=db.execute('select pc,count(*) from pc_sample where run_id=? and cycle>? group by pc order by count(*) desc limit 8',(rid,max(0,(last or 0)-10000000))).fetchall()
 print('pcs',rows)
 print('events',db.execute("select class,etype,count(*) from event where run_id=? and class in ('assert','warn','storamic') group by class,etype order by count(*) desc limit 8",(rid,)).fetchall())
PY
