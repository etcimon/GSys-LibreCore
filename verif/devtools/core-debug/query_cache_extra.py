import sys
sys.path.insert(0,'.devin-tmp')
from qsql_helper import run_remote_py
code='''
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for rid in [767,840,807,772,822]:
 kv=dict(con.execute("select key,value from kv where run_id=? and section='mc_cache'",(rid,)))
 print(rid,'quietblk',kv.get('l3_pf_quietblk'),'usehit',kv.get('l3_pf_usehit'),'usemerge',kv.get('l3_pf_usemerge'),'l2mshr',kv.get('l2_mshr_full'))
 print(' l3cand/wait/noport/probebusy',kv.get('l3_pf_cand'),kv.get('l3_pf_wait'),kv.get('l3_pf_noport'),kv.get('l3_pf_probebusy'))
con.close()
'''
run_remote_py(code)
