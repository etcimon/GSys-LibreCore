import sys
sys.path.insert(0, '.devin-tmp')
from qsql_helper import run_remote_py
code=r'''
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for rid in [499,719]:
 print('\nRID',rid)
 for row in db.execute("select cycle,aux,substr(raw,1,260) from event where run_id=? and etype='progress.cycprog' order by cycle limit 30",(rid,)):
  print(row)
'''
run_remote_py(code,40)
