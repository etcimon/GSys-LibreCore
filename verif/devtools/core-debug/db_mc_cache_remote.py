import sqlite3
p='/opt/testharness/tracedb/hyp8-trace.sqlite'
db=sqlite3.connect(p)
print('recent mc runs')
for r in db.execute("select id,tag,test,last_cycle,verdict from run where tag like 'mc-directed%' or test like 'mc_l%' order by id desc limit 30"):
 print(r)
print('cache kv')
for rid in [499,601,718,719,724,725]:
 row=db.execute('select id,tag,test,last_cycle from run where id=?',(rid,)).fetchone()
 print('RUN',row)
 for k,v in db.execute("select key,value from kv where run_id=? and (key like 'l2_%' or key like 'l3_%' or key like 'hub_aw%' or key like 'mc%') order by key",(rid,)):
  print(k,v)
