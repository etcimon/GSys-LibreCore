python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for tag in ['hyp8-bootwitness-camref-canonical2500r']:
 rid=db.execute('select id from run where tag=? and test="boot"',(tag,)).fetchone()[0]
 print(tag)
 for row in db.execute('select line_no,cycle,ktime,substr(text,1,120) from uart where run_id=? order by line_no limit 12',(rid,)): print(row)
 print('last')
 for row in db.execute('select line_no,cycle,ktime,substr(text,1,120) from uart where run_id=? order by line_no desc limit 5',(rid,)): print(row)
PY
