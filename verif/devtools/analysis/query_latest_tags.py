import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
con.row_factory=sqlite3.Row
for tag in ['mc-directed-l3pf4xpg-t1','mc-directed-l3pf4xpgq-t1','mc-directed-l3pf4xpgqr-t1']:
 print('TAG',tag)
 for r in con.execute("select id,test,last_cycle,verdict,ingested_utc from run where tag=? order by test,id",(tag,)):
  print(dict(r))
  for k in ['l3_hit','l3_miss','l3_pf_issue','l3_pf_useful','l3_pf_drop','l3_pf_cand','l3_pf_wait','l3_pf_dmshr','l2_hit','l2_miss']:
   v=con.execute("select value from kv where run_id=? and section='mc_cache' and key=?",(r['id'],k)).fetchone()
   print(' ',k,v['value'] if v else '-')
con.close()
