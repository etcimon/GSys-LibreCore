import sqlite3, json
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite'); con.row_factory=sqlite3.Row
for run in [499,719,725,740]:
 print('\nRUN',run)
 print('runmeta',dict(con.execute('select id,tag,test,verdict,last_cycle from run where id=?',(run,)).fetchone()))
 print('kv')
 for r in con.execute('select section,key,value from kv where run_id=? order by section,key',(run,)):
  print(r['section'],r['key'],r['value'])
 print('final census hart0')
 rows=list(con.execute("select * from census where run_id=? and hart=0 order by cycle desc limit 2",(run,)))
 for row in rows:
  print('cycle',row['cycle'],'kind',row['kind'],'ret',row['ret'],'ipc',row['ipc'])
  try:
   d=json.loads(row['detail']); print(json.dumps(d,sort_keys=True)[:2000])
  except Exception: print(str(row['detail'])[:1000])
