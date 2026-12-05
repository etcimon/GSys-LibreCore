python3 - <<'PY'
import sqlite3, json
p='/opt/testharness/tracedb/hyp8-trace.sqlite'
db=sqlite3.connect(p)
ids={}
for tag in ['hyp8-witness-zicclsmfix','hyp8-witness-zicclsm-all3','hyp8-witness-zicclsm-all4']:
 row=db.execute('select id,last_cycle,log_mtime,verdict from run where tag=?',(tag,)).fetchone()
 ids[tag]=row[0] if row else None
 print('RUN',tag,row)
 if not row: continue
 rid=row[0]
 print(' events by class/etype')
 for r in db.execute('select class,etype,count(*),min(cycle),max(cycle) from event where run_id=? group by class,etype order by min(cycle) limit 30',(rid,)):
  print(' ',r)
 print(' event count nonprogress',db.execute("select count(*) from event where run_id=? and class not in ('verdict','tlb','wbuf','progress.cycprog')",(rid,)).fetchone()[0])
 print(' threads')
 for r in db.execute('select core,hart,retired,ipc,last_cycle,max_gap,wfi from thread where run_id=? order by core,hart',(rid,)):
  print(' ',r)
 print(' census last per core/hart-ish rows')
 for r in db.execute('select cycle,hart,kind,ret,ipc,mem_viol,lu_replay,detail from census where run_id=? and cycle=(select max(cycle) from census where run_id=?) order by hart,kind limit 20',(rid,rid)):
  print(' ',str(r)[:500])
 print(' uart count',db.execute('select count(*) from uart where run_id=?',(rid,)).fetchone()[0])
 for r in db.execute('select line_no,cycle,ktime,text from uart where run_id=? order by line_no desc limit 5',(rid,)):
  print(' uart',r)
print('COMPARE classes')
for tag,rid in ids.items():
 if rid:
  print(tag, db.execute("select count(*) from event where run_id=? and class='hang'",(rid,)).fetchone()[0], 'hang rows')
  for r in db.execute("select etype,pc,addr,aux,count(*),min(cycle),max(cycle) from event where run_id=? and class='hang' group by etype,pc,addr,aux order by min(cycle) limit 10",(rid,)):
   print(' ',r)
PY
