import sqlite3,json
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for run in [765,766,767,770,771,772]:
 row=con.execute("select test,cycles,verdict,cache_counters from runs where id=?",(run,)).fetchone()
 if row:
  cc=json.loads(row[3] or '{}')
  print(run,row[0],row[1],row[2],'l2full',cc.get('l2_mshr_full'),'l2hm',cc.get('l2_hit'),cc.get('l2_miss'),'l2pf',cc.get('l2_pf_issue'),cc.get('l2_pf_useful'),cc.get('l2_pf_drop'))
con.close()
