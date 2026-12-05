python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for tag in ['hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-storamicbopt2500']:
 row=db.execute('select id,last_cycle from run where tag=? and test="boot"',(tag,)).fetchone()
 print(tag,row)
 if not row: continue
 rid=row[0]
 for cyc,pc in db.execute('select cycle,pc from pc_sample where run_id=? and cycle<=1000000 order by cycle limit 20',(rid,)):
  a=int(pc,16);sym=db.execute('select name,addr from symbol where addr<=? order by addr desc limit 1',(a,)).fetchone()
  print(' ',cyc,pc,sym[0] if sym else '?')
PY
