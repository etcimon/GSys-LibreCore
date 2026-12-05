#!/usr/bin/env python3
import sys
sys.path.insert(0,'.devin-tmp')
from qsql_helper import run_remote_py
code=r'''
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
tags=['mc-directed-l3pf4xpgqr-t1','mc-directed-l2pfm4-t1','mc-directed-l2pfonly-t1','mc-directed-mshr4only-t1','mc-directed-l2pfm4uhint-t1','mc-directed-l2pfm4fullset-t1','mc-directed-l2pfm4fsarb-t1','mc-directed-l2es-t1','mc-directed-fsarb-l3d8q0-t1','mc-directed-l2pfevict-t1','mc-directed-hitmax-t1','mc-directed-hitmaxm8-t1','mc-directed-hitmaxwmff-t1','mc-directed-hitmaxnr-t1','mc-directed-hitmaxnrd8-t1','mc-directed-hitmaxnrd8scan-t1','mc-directed-hitmaxnrx4-t1','mc-directed-hitmaxnrx4d8-t1','mc-directed-hitmaxd8-t1','mc-directed-hitmaxwm-t1',
    'mc-directed-hitmaxbmpf-t1','mc-directed-hitmaxl2es-t1','mc-directed-hitmaxwml2es-t1']
for test in ['mc_l2_write_read','mc_l3_stride_scan']:
 print('TEST',test)
 for tag in tags:
  rows=list(con.execute("select id,verdict,last_cycle from run where tag=? and test=? order by id",(tag,test)))
  if not rows: continue
  rid,verdict,cyc=rows[-1]
  kv=dict(con.execute("select key,value from kv where run_id=? and section='mc_cache'",(rid,)))
  def i(k):
   try:return int(kv.get(k,0) or 0)
   except:return 0
  l2h,l2m,l3h,l3m=i('l2_hit'),i('l2_miss'),i('l3_hit'),i('l3_miss')
  l1a,l1m=i('l1_acc'),i('l1_miss')
  l1pct=100*(l1a-l1m)/max(1,l1a) if l1a else -1.0
  l2pct=100*l2h/max(1,l2h+l2m);l3pct=100*l3h/max(1,l3h+l3m);comb=100*(l2h+l3h)/max(1,l2h+l2m)
  dram_miss=max(0,l2m-l3h)
  drampct=100*dram_miss/max(1,l2h+l2m)
  cnd=i('l3_pf_cand'); iss=i('l3_pf_issue'); ratio=(cnd/iss) if iss else 0.0
  print('%s %s cyc=%s l1%%=%.1f l2%%=%.1f l3%%=%.1f comb%%=%.1f dramiss=%s(%.1f%%) l2pf=%s/%s/d%s l3pf=%s/%s/d%s cand/iss=%s/%s(%.1fx) wait=%s probebusy=%s row=%s'%(
    tag,verdict,cyc,l1pct,l2pct,l3pct,comb,dram_miss,drampct,i('l2_pf_issue'),i('l2_pf_useful'),i('l2_pf_drop'),iss,i('l3_pf_useful'),i('l3_pf_drop'),cnd,iss,ratio,i('l3_pf_wait'),i('l3_pf_probebusy'),rid))
con.close()
'''
run_remote_py(code)
