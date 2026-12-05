import sqlite3, json
p='/opt/testharness/tracedb/hyp8-trace.sqlite'
db=sqlite3.connect(p)
sel='''select id,tag,test,last_cycle,verdict from run where
 (test='mc_l3_stride_scan' and id in (499,719,725,740)) or
 (test='mc_l2_write_read' and id in (601,718,724,739)) order by test,id'''
rows=list(db.execute(sel))
print('RUNS')
for r in rows: print(r)
keys=['l2_hit','l2_miss','l3_hit','l3_miss','l3_pf_issue','l3_pf_useful','l3_pf_drop','l3_pf_cand','l3_pf_wait','l3_pf_noport','l3_pf_probebusy','l3_pf_dtag','l3_pf_dinflt','l3_pf_dwtrk','l3_pf_dway','l3_pf_dmshr','l3_pf_usehit','l3_pf_usemerge']
print('KV')
for r in rows:
 rid=r[0]
 vals={k:v for k,v in db.execute('select key,value from kv where run_id=?',(rid,)) if k in keys}
 print(rid,r[2],r[3],vals)
print('CENSUS_FINAL_H0')
for r in rows:
 rid=r[0]
 row=db.execute("select cycle,ret,ipc,detail from census where run_id=? and hart=0 order by cycle desc limit 1",(rid,)).fetchone()
 print(rid,r[2],row)
