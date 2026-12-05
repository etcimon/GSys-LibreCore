import sys
sys.path.insert(0, '.devin-tmp')
from qsql_helper import run_remote_py
code = """
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for r in db.execute('select id,tag,test from run where id in (499,601,707,715,718,719,724,725) order by id'):
 print(r)
"""
run_remote_py(code,30)
