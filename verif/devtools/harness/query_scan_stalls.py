import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
con.row_factory=sqlite3.Row
tables=[r[0] for r in con.execute("select name from sqlite_master where type='table'").fetchall()]
print('TABLES',tables)
candidates=[t for t in tables if 'mc' in t.lower()]
print('CANDIDATES',candidates)
tbl=candidates[0]
cols=[r[1] for r in con.execute('pragma table_info('+tbl+')').fetchall()]
print('COLS',','.join(cols))
for run in [499,740]:
 r=con.execute('select * from '+tbl+' where id=?',(run,)).fetchone()
 print('RUN',run)
 if r:
  for k in cols:
   if any(x in k.lower() for x in ['ld','l2','l3','inflight','notissued','stall','empty','mem','ret','cycle','cycles','alu','fpri','lsu']):
    print(k,r[k])
con.close()
