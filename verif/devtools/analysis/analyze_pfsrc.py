#!/usr/bin/env python3
import sys
sys.path.insert(0,'.devin-tmp')
from qsql_helper import run_remote_py
code=r'''
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for test in ['mc_l2_write_read','mc_l3_stride_scan']:
 print('TEST',test)
 rows=list(con.execute("select id,tag,verdict,last_cycle from run where tag like 'mc-directed-%' and test=? order by id",(test,)))
 for rid,tag,verdict,cyc in rows:
  kv=dict(con.execute("select key,value from kv where run_id=? and section='mc_cache'",(rid,)))
  if 'l3_dhit' not in kv: continue
  def i(k):
   try:return int(kv.get(k,0) or 0)
   except:return 0
  l2h,l2m=i('l2_hit'),i('l2_miss'); dh,dm=i('l3_dhit'),i('l3_dmiss'); ph,pm=i('l3_phit'),i('l3_pmiss')
  denom=max(1,l2h+l2m)
  cap,fire,retry=i('l3_pf_cap'),i('l3_pf_fire'),i('l3_pf_retry')
  mf,osum=i('l3_mshr_full'),i('l3_mshr_occsum')
  l2st=(i('l2_st_idle'),i('l2_st_tag'),i('l2_st_hit'),i('l2_st_serve'),i('l2_st_bypass'))
  l3st=(i('l3_st_idle'),i('l3_st_tag'),i('l3_st_hit'),i('l3_st_serve'),i('l3_st_bypass'))
  print('%s %s cyc=%s l2%%=%.1f l3dem%%=%.1f dcomb%%=%.1f l3src d=%s/%s p=%s/%s cap/fire/retry=%s/%s/%s mshr full/osum=%s/%s l2st=%s l3st=%s row=%s'%(
   tag,verdict,cyc,100*l2h/denom,100*dh/max(1,dh+dm),100*(l2h+dh)/denom,dh,dm,ph,pm,cap,fire,retry,mf,osum,l2st,l3st,rid))
con.close()
'''
run_remote_py(code)
