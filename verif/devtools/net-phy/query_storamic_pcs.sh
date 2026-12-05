python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
row=db.execute("select id from run where tag='hyp8-bootwitness-camref-storamicbopt2500' and test='boot'").fetchone()
print('run',row)
if row:
 rid=row[0]
 print('pc samples')
 for cyc,pc in db.execute('select cycle,pc from pc_sample where run_id=? order by cycle desc limit 12',(rid,)):
  a=int(pc,16)
  sym=db.execute('select name,addr,size from symbol where addr<=? order by addr desc limit 1',(a,)).fetchone()
  print(cyc,pc,sym, 'off=%x'%(a-sym[1]) if sym else '')
 print('events last')
 for r in db.execute('select cycle,etype,substr(raw,1,150) from event where run_id=? order by cycle desc limit 8',(rid,)): print(r)
PY
