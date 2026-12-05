import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for t in ['run','etype','event','census','kv']:
 print('TABLE',t)
 for r in con.execute('pragma table_info('+t+')').fetchall(): print(' ',r)
 print('sample')
 for r in con.execute('select * from '+t+' limit 3').fetchall(): print(' ',r)
con.close()
