import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
import base64
remote_code=r'''
import sqlite3,re,collections
DB='/opt/testharness/tracedb/hyp8-trace.sqlite'
db=sqlite3.connect(DB); db.row_factory=sqlite3.Row
runs=list(db.execute("select id,tag,test,last_cycle from run where id in (724,725,738,739,740,751,752,753) order by test,id"))
print('RUNS')
for r in runs: print(dict(r))
print('\nKV_COMPARE')
keys=['cycles','l2_hit','l2_miss','l3_hit','l3_miss','l3_pf_issue','l3_pf_useful','l3_pf_drop','l3_pf_cand','l3_pf_wait','l3_pf_probebusy','l3_pf_dmshr','hub_aw_hold_other','l2_posted','l2_rdtrk']
for r in runs:
 vals={}
 for k in keys:
  row=db.execute('select value from kv where run_id=? and key=?',(r['id'],k)).fetchone()
  vals[k]=row[0] if row else '-'
 print(r['test'],r['tag'],r['id'],vals)
print('\nFINAL_CENSUS_HART0_DETAIL')
for r in runs:
 rows=list(db.execute("select cycle,hart,kind,ret,ipc,detail from census where run_id=? order by cycle desc,hart limit 16",(r['id'],)))
 # select highest-cycle rows per hart 0-ish or all details containing core0? print first 4 unique hart rows
 print('RUN',r['id'],r['test'],r['tag'])
 for c in rows[:8]:
  print(dict(c))
print('\nEVENT_CLASS_SUMMARY')
for r in runs:
 rows=list(db.execute("select class,etype,count(*) n,min(cycle) first,max(cycle) last from event where run_id=? group by class,etype order by n desc limit 20",(r['id'],)))
 print('RUN',r['id'],r['test'],r['tag'])
 for x in rows: print(dict(x))
'''
b64=base64.b64encode(remote_code.encode()).decode()
r=th.Remote(th.HOST); r.start_master()
p=r.run('printf %s '+b64+' | base64 -d >/tmp/cmpmcdeep.py && python3 /tmp/cmpmcdeep.py',check=False,capture=True,timeout=60)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-2000:])
r.close()
