import sys
sys.path.insert(0, '.devin-tmp')
from qsql_helper import run_remote_py
code=r'''
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
db.row_factory=sqlite3.Row
scan=[499,719,725]
wr=[601,707,715,718,724]
print('KV_COMPARE')
keys=['cycles','l3_hit','l3_miss','l3_pf_issue','l3_pf_useful','l3_pf_drop','l3_pf_cand','l3_pf_wait','l3_pf_noport','l3_pf_probebusy','hub_aw_hold_other','wbusy','inv_adm','mem_nready','rr_loss','aw_fire','ar_fire']
for rid in scan+wr:
    r=db.execute('select * from run where id=?',(rid,)).fetchone()
    if not r: continue
    print('\nRID',rid,r['tag'],r['test'],'cycles',r['last_cycle'])
    for k in keys:
        row=db.execute('select value from kv where run_id=? and key=?',(rid,k)).fetchone()
        if row: print(k,row[0])
print('\nRAW_CENSUS_FINAL_H0')
for rid in scan+wr:
    r=db.execute('select test from run where id=?',(rid,)).fetchone()
    if not r: continue
    print('\nRID',rid,r['test'])
    row=db.execute('select detail from census where run_id=? and hart=0 order by cycle desc limit 1',(rid,)).fetchone()
    print(row[0] if row else 'NONE')
print('\nRET_FINAL')
for rid in scan+wr:
    print('RID',rid, [dict(x) for x in db.execute('select hart,max(ret) mr,max(cycle) mc from census where run_id=? group by hart order by hart',(rid,))])
'''
run_remote_py(code,80)
