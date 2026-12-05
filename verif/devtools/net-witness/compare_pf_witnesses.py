import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
con.row_factory=sqlite3.Row
keys=['l2_hit','l2_miss','l3_hit','l3_miss','l3_pf_issue','l3_pf_useful','l3_pf_drop','l3_pf_cand','l3_pf_wait','l3_pf_noport','l3_pf_probebusy','l3_pf_dtag','l3_pf_dinflt','l3_pf_dwtrk','l3_pf_dway','l3_pf_dmshr','l3_pf_usehit','l3_pf_usemerge','l2_mshr_full']
tags=['mc-cycq2-l3-t1','mc-directed-wfifo-t1','mc-directed-l3pf4-t1','mc-directed-l3pf4xpg-t1','mc-directed-l3pf4xpgq-t1','mc-directed-l3pf4xpgqr-t1']
for test in ['mc_l2_write_read','mc_l3_stride_scan']:
 print('\nTEST',test)
 print('tag run cycles ' + ' '.join(keys))
 for tag in tags:
  row=con.execute("select id,last_cycle from run where tag=? and test=? and verdict='pass' order by id desc limit 1",(tag,test)).fetchone()
  if not row: continue
  vals=[]
  for k in keys:
   v=con.execute('select value from kv where run_id=? and section="mc_cache" and key=? limit 1',(row['id'],k)).fetchone()
   vals.append(str(v[0]) if v else '-')
  print(tag,row['id'],row['last_cycle'],' '.join(vals))
 print('census hart0 final')
 for tag in tags:
  row=con.execute("select id from run where tag=? and test=? and verdict='pass' order by id desc limit 1",(tag,test)).fetchone()
  if not row: continue
  c=con.execute("select cycle,ret,ipc,detail from census where run_id=? and hart=0 and kind='final.core0' order by cycle desc limit 1",(row['id'],)).fetchone()
  if c: print(tag,row['id'],c['detail'].split(' at=')[0])
