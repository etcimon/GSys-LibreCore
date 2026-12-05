import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote_code=r'''
import sqlite3
DB='/opt/testharness/tracedb/hyp8-trace.sqlite'
db=sqlite3.connect(DB); db.row_factory=sqlite3.Row
ids=[724,725,739,740,752,753,766,767]
keys=['l2_hit','l2_miss','l3_hit','l3_miss','l3_pf_issue','l3_pf_useful','l3_pf_drop','l3_pf_cand','l3_pf_wait','l3_pf_noport','l3_pf_probebusy','l3_pf_dtag','l3_pf_dinflt','l3_pf_dwtrk','l3_pf_dway','l3_pf_dmshr','l3_pf_usehit','l3_pf_usemerge','l2_posted','l2_rdtrk','hub_aw_hold_other']
print('id tag test cycles '+' '.join(keys))
for rid in ids:
 r=db.execute('select id,tag,test,last_cycle from run where id=?',(rid,)).fetchone()
 if not r: continue
 vals=[]
 for k in keys:
  x=db.execute('select value from kv where run_id=? and key=?',(rid,k)).fetchone()
  vals.append(str(x[0]) if x else '-')
 print(r['id'],r['tag'],r['test'],r['last_cycle'],' '.join(vals))
print('CENSUS_FINAL')
for rid in ids:
 rows=list(db.execute('select cycle,hart,kind,ret,ipc,detail from census where run_id=? order by cycle desc limit 8',(rid,)))
 print('RUN',rid)
 for x in rows[:3]: print(dict(x))
'''
b64=base64.b64encode(remote_code.encode()).decode()
r=th.Remote(th.HOST); r.start_master()
p=r.run('printf %s '+b64+' | base64 -d >/tmp/qpf.py && python3 /tmp/qpf.py',check=False,capture=True,timeout=40)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-1000:])
r.close()
