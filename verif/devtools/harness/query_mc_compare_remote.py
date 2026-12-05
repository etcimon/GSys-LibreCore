import sqlite3,sys
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
con.row_factory=sqlite3.Row
keys=['l2_hit','l2_miss','l2_bypass','l3_hit','l3_miss','l2_pf_issue','l2_pf_useful','l2_pf_drop','l3_pf_issue','l3_pf_useful','l3_pf_drop','l3_pf_cand','l3_pf_wait','l3_pf_noport','l3_pf_probebusy','l3_pf_dtag','l3_pf_dinflt','l3_pf_dwtrk','l3_pf_dway','l3_pf_dmshr','l3_pf_usehit','l3_pf_usemerge','l2_mshr_full','l2_rdtrk','hub_aw_hold_other']
def kv(run,k):
 r=con.execute('select value from kv where run_id=? and key=?',(run,k)).fetchone()
 return r[0] if r else '-'
for tag in sys.argv[1:]:
 print('TAG',tag)
 for test in ['mc_boot_sanity','mc_l2_write_read','mc_l3_stride_scan']:
  r=con.execute('select * from run where tag=? and test=?',(tag,test)).fetchone()
  if not r: continue
  print(test,'row',r['id'],'verdict',r['verdict'],'cycles',r['last_cycle'],'int',r['int_tag'])
  if test=='mc_boot_sanity': continue
  print(' '+' '.join(f'{k}={kv(r["id"],k)}' for k in keys))
con.close()
