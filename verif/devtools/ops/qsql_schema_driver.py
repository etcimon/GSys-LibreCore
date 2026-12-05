import sys
sys.path.insert(0, '.devin-tmp')
from qsql_helper import run_remote_py

code = r'''
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for name,sql in db.execute("select name,sql from sqlite_master where type='table' order by name"):
 print('TABLE',name)
 print((sql or '').replace('\n',' ')[:1200])
'''
run_remote_py(code, 40)
