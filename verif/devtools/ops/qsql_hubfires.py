import sys
sys.path.insert(0, '.devin-tmp')
from qsql_helper import run_remote_py
code=r'''
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
keys=['hub_ar_fire','hub_aw_fire','hub_aw_wbusy','hub_aw_inv','hub_aw_mem','hub_aw_rr']
for rid in [499,719,601,707,715]:
 print('RID',rid,list(db.execute('select key,value from kv where run_id=? and key in (\'hub_ar_fire\',\'hub_aw_fire\',\'hub_aw_wbusy\',\'hub_aw_inv\',\'hub_aw_mem\',\'hub_aw_rr\') order by key',(rid,))))
'''
run_remote_py(code,30)
