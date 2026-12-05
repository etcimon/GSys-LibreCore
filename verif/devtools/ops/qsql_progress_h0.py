import sys
sys.path.insert(0, '.devin-tmp')
from qsql_helper import run_remote_py
code=r'''
import sqlite3,re
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for rid in [499]:
 print('RID',rid)
 q="select cycle,aux,raw from event where run_id=? and etype='progress.cycprog' and core=0 and hart=0 order by cycle"
 for cyc,aux,raw in db.execute(q,(rid,)):
  m=re.search(r'last_pc=([0-9a-f]+)',raw or '')
  print(cyc,aux,m.group(1) if m else '?')
'''
run_remote_py(code,40)
