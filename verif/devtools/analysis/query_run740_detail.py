import sqlite3, json
p='/opt/testharness/tracedb/hyp8-trace.sqlite'
con=sqlite3.connect(p); con.row_factory=sqlite3.Row
print('tables', [r[0] for r in con.execute("select name from sqlite_master where type='table'")])
for t in [r[0] for r in con.execute("select name from sqlite_master where type='table'")]:
 try:
  cols=[r[1] for r in con.execute(f'pragma table_info({t})')]
  print(t,cols[:20])
 except: pass
print('run740 rows')
for t in [r[0] for r in con.execute("select name from sqlite_master where type='table'")]:
 cols=[r[1] for r in con.execute(f'pragma table_info({t})')]
 if 'run_id' in cols:
  rows=list(con.execute(f'select * from {t} where run_id=740 limit 5'))
  print('TABLE',t,'n',len(rows))
  for row in rows: print(dict(row))
