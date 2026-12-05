python3 - <<'PY'
import sqlite3,re
p='/opt/testharness/tracedb/hyp8-trace.sqlite'; db=sqlite3.connect(p); db.row_factory=sqlite3.Row
rid=642
print('cycprog boot-hart samples around freeze/milestones')
# parse cycprog event raw for core0 hart0; inspect raw format examples
for r in db.execute("select cycle,raw from event where run_id=? and etype='progress.cycprog' and cycle in (13000000,14000000,14500000,15000000,20000000,30000000,49500000) limit 30",(rid,)):
 print(r['cycle'],r['raw'][:700])
print('hang exact')
for r in db.execute("select cycle,core,hart,pc,aux,raw from event where run_id=? and class='hang' order by cycle",(rid,)):
 print(dict(r))
print('thread summary')
for r in db.execute('select * from thread where run_id=? order by core,hart',(rid,)): print(dict(r))
print('uart by cycle exact nearest rows')
for r in db.execute('select line_no,cycle,text from uart where run_id=? order by line_no',(rid,)): print(dict(r))
print('run kv interesting')
for r in db.execute("select section,key,value from kv where run_id=? and (key like '%sha%' or key like '%argv%' or key like '%model%' or key like '%tuning%' or key like '%verilator%') limit 80",(rid,)): print(dict(r))
print('run row')
print(dict(db.execute('select * from run where id=642').fetchone()))
PY
