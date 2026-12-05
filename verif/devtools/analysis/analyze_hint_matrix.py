#!/usr/bin/env python3
"""Summarize directed SQL evidence for the L2 prefetch hint/fullset witness matrix."""
import sys
sys.path.insert(0,'.devin-tmp')
from qsql_helper import run_remote_py

code=r'''
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
tags=['mc-directed-l3pf4xpgqr-t1','mc-directed-l2pfm4-t1','mc-directed-l2pfonly-t1','mc-directed-mshr4only-t1','mc-directed-l2pfm4uhint-t1','mc-directed-l2pfm4uhintfull-t1','mc-directed-l2pfm4fullset-t1','mc-directed-l2pfm4fsarb-t1','mc-directed-l2es-t1','mc-directed-fsarb-l3d8q0-t1','mc-directed-l2pfevict-t1','mc-directed-hitmax-t1','mc-directed-hitmaxm8-t1','mc-directed-hitmaxwmff-t1','mc-directed-hitmaxnr-t1','mc-directed-hitmaxnrd8-t1','mc-directed-hitmaxnrd8scan-t1','mc-directed-hitmaxnrx4-t1','mc-directed-hitmaxnrx4d8-t1','mc-directed-hitmaxd8-t1','mc-directed-hitmaxwm-t1',
    'mc-directed-hitmaxbmpf-t1','mc-directed-hitmaxl2es-t1','mc-directed-hitmaxwml2es-t1']
keys=['l2_hit','l2_miss','l2_pf_issue','l2_pf_useful','l2_pf_drop','l2_pf_fullskip','l2_mshr_full','l3_hit','l3_miss','l3_pf_cand','l3_pf_wait','l3_pf_noport','l3_pf_probebusy','l3_pf_issue','l3_pf_useful','l3_pf_drop']
for test in ['mc_l2_write_read','mc_l3_stride_scan']:
 print('\nTEST',test)
 print('tag verdict cycles '+' '.join(keys))
 for tag in tags:
  rows=list(con.execute("select id,verdict,last_cycle from run where tag=? and test=? order by id",(tag,test)))
  if not rows: continue
  rid,verdict,cyc=rows[-1]
  kv=dict(con.execute("select key,value from kv where run_id=? and section='mc_cache'",(rid,)))
  print(tag,verdict,cyc,' '.join(str(kv.get(k,'-')) for k in keys),'run',rid)
con.close()
'''
run_remote_py(code)
