import sqlite3
p='/opt/testharness/tracedb/hyp8-trace.sqlite'
db=sqlite3.connect(p)
for r in db.execute('select id,tag,test,last_cycle,verdict from run where id>=727 order by id'):
 print(r)
