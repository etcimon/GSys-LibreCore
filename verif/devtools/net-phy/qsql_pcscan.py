import sys
sys.path.insert(0, '.devin-tmp')
from qsql_helper import run_remote_py
code=r'''
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for rid in [499,719]:
 print('\nRID',rid,'pc_sample count',db.execute('select count(*) from pc_sample where run_id=?',(rid,)).fetchone()[0])
 print('top pc overall')
 for row in db.execute('select pc,count(*) n,min(cycle) minc,max(cycle) maxc from pc_sample where run_id=? and hart=0 group by pc order by n desc limit 16',(rid,)):
  print(row)
 print('window top pcs')
 for lo,hi in [(0,100000),(100000,250000),(250000,450000),(450000,650000),(650000,900000)]:
  rows=list(db.execute('select pc,count(*) n from pc_sample where run_id=? and hart=0 and cycle>=? and cycle<? group by pc order by n desc limit 5',(rid,lo,hi)))
  print(lo,hi,rows)
'''
run_remote_py(code,50)
