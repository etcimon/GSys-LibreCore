import sys
sys.path.insert(0,'.devin-tmp')
from qsql_helper import run_remote_py
code='''
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for rid in [840,814]:
 print('RUN',rid)
 for row in con.execute('select etype,count(*),min(cycle),max(cycle) from event where run_id=? group by etype order by count(*) desc limit 30',(rid,)):
  print(row)
con.close()
'''
run_remote_py(code)
