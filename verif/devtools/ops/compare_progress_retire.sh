python3 - <<'PY'
import sqlite3,json
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for tag in ['hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-storamicbopt2500']:
 row=db.execute('select id,last_cycle from run where tag=? and test="boot"',(tag,)).fetchone()
 print(tag,row)
 if row:
  for cyc,raw in db.execute('select cycle,raw from event where run_id=? and etype="progress.cycprog" and cycle in (1000000,2000000,3000000,4000000) order by cycle',(row[0],)):
   import re
   m=re.search(r'retired=(\d+)',raw)
   print(cyc,m.group(1) if m else '?')
PY
