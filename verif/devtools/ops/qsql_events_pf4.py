import sys
sys.path.insert(0, '.devin-tmp')
from qsql_helper import run_remote_py
code=r'''
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
db.row_factory=sqlite3.Row
for rid in [719,725]:
    print('RID',rid)
    for r in db.execute('select class,etype,count(*) n,min(cycle) minc,max(cycle) maxc from event where run_id=? group by class,etype order by n desc limit 30',(rid,)):
        print(dict(r))
'''
run_remote_py(code,60)
