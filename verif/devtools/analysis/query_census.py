import sys
sys.path.insert(0,'.devin-tmp')
from qsql_helper import run_remote_py
code='''
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for rid in [767,840]:
 print('RUN',rid)
 rows=list(con.execute('select cycle,hart,kind,ret,ipc,detail from census where run_id=? order by cycle desc limit 8',(rid,)))
 for r in rows: print(r)
con.close()
'''
run_remote_py(code)
