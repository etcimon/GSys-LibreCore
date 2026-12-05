import sys
sys.path.insert(0, '.devin-tmp')
from qsql_helper import run_remote_py

code = r'''
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
db.row_factory=sqlite3.Row
print('cols', [x[1] for x in db.execute('pragma table_info(run)')])
for r in db.execute("select * from run where tag in ('mc-directed-l3pf4-t1','mc-directed-wfifo-t1','mc-cycq2-l3-t1') order by id desc limit 20"):
    print(dict(r))
'''
run_remote_py(code, 60)
