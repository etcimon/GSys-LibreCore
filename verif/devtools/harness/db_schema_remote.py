import sqlite3
p='/opt/testharness/tracedb/hyp8-trace.sqlite'
db=sqlite3.connect(p)
tables=[x[0] for x in db.execute("select name from sqlite_master where type='table'")]
print('tables', tables)
for t in tables:
 print('SCHEMA', t, [tuple(x) for x in db.execute('pragma table_info(%s)'%t)])
