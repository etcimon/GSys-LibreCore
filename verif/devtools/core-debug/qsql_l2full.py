import sys
sys.path.insert(0, '.devin-tmp')
from qsql_helper import run_remote_py
code=r"""
import sqlite3,json
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
print(db.execute("select sql from sqlite_master where name='run'").fetchone()[0][:1000])
cols=[r[1] for r in db.execute('pragma table_info(run)')]
print('COLS',cols)
for rid in [765,766,767,770,771,772]:
 row=db.execute('select * from run where id=?',(rid,)).fetchone()
 if row:
  d=dict(zip(cols,row))
  print('ROW',rid,{k:d.get(k) for k in cols if k in ('id','test','cycles','verdict','cache_counters','cacheCounters','counters')})
"""
run_remote_py(code,30)
