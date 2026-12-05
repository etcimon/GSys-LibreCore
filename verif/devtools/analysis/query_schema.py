import sys
sys.path.insert(0,'.devin-tmp')
from qsql_helper import run_remote_py
code='''
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for r in con.execute("select name,sql from sqlite_master where type='table'"):
 print(r[0],r[1][:500])
con.close()
'''
run_remote_py(code)
