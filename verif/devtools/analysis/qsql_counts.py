import sys
sys.path.insert(0, '.devin-tmp')
from qsql_helper import run_remote_py
code=r'''
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for rid in [499,719]:
 print(rid,'rvfi',db.execute('select count(*) from rvfi where run_id=?',(rid,)).fetchone()[0],
       'uart',db.execute('select count(*) from uart where run_id=?',(rid,)).fetchone()[0],
       'thread',list(db.execute('select * from thread where run_id=?',(rid,))))
'''
run_remote_py(code,30)
