import sys
sys.path.insert(0,'.devin-tmp')
from qsql_helper import run_remote_py
code='''
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for rid,tag,test in con.execute("select id,tag,test from run where id in (767,840,807,772,822,814) order by id"):
 print('RUN',rid,tag,test)
 for sec in ['mc_l2mshr']:
  kv=dict(con.execute("select key,value from kv where run_id=? and section=?",(rid,sec)))
  print(sec,kv)
con.close()
'''
run_remote_py(code)
