import sqlite3,re
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
con.row_factory=sqlite3.Row
for run in [499,740,741]:
 r=con.execute('select * from run where id=?',(run,)).fetchone()
 print('RUN',run,dict(r) if r else None)
 if not r: continue
 print(' KV')
 for row in con.execute("select key,value from kv where run_id=? and section='mc_cache' order by key",(run,)):
  print(' ',row['key'],row['value'])
 print(' CENSUS_FINAL')
 rows=list(con.execute('select * from census where run_id=? order by cycle desc limit 2',(run,)))
 for c in reversed(rows): print(' ',c['cycle'],c['detail'])
con.close()
