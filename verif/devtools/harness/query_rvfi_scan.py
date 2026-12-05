import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for run in [740]:
 print('run',run,'rvfi count',con.execute('select count(*) from rvfi where run_id=?',(run,)).fetchone()[0])
 print('pc count',con.execute('select count(*) from pc_sample where run_id=?',(run,)).fetchone()[0])
 print('events count',con.execute('select count(*) from event where run_id=?',(run,)).fetchone()[0])
 for row in con.execute('select anchor,count(*),min(cycle),max(cycle) from rvfi where run_id=? group by anchor',(run,)):
  print('rvfi anchor',row)
 for row in con.execute('select region,count(*),min(cycle),max(cycle) from pc_sample where run_id=? group by region order by count(*) desc limit 10',(run,)):
  print('pc region',row)
