import sys
sys.path.insert(0, '.devin-tmp')
from qsql_helper import run_remote_py
code=r'''
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for rid in [499,719,601,707,715]:
 print('\nRID',rid)
 for row in db.execute("select detail from census where run_id=? and hart=0 order by cycle desc limit 1",(rid,)):
  print(row[0])
'''
run_remote_py(code,40)
