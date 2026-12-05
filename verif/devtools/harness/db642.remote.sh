python3 - <<'PY'
import sqlite3
p='/opt/testharness/tracedb/hyp8-trace.sqlite'; db=sqlite3.connect(p); db.row_factory=sqlite3.Row
for t in ['run','event','census','uart','pc_sample','thread','symbol','kv']:
 print('SCHEMA',t)
 for r in db.execute('pragma table_info(%s)'%t): print(tuple(r))
print('COUNTS id642')
for t in ['event','census','uart','pc_sample','thread','symbol','kv']:
 try: print(t,db.execute('select count(*) from %s where run_id=642'%t).fetchone()[0])
 except Exception as e: print(t,e)
print('event breakdown id642')
for r in db.execute('select class,etype,count(*) n,min(cycle) mn,max(cycle) mx from event where run_id=642 group by class,etype order by n desc'): print(dict(r))
print('uart id642')
for r in db.execute('select * from uart where run_id=642 order by cycle limit 30'): print(dict(r))
print('verdict events id642')
for r in db.execute("select * from event where run_id=642 and class='verdict' order by cycle limit 20"): print(dict(r))
print('hang/top events id642')
for r in db.execute("select cycle,class,etype,hart,pc,msg from event where run_id=642 and class in ('hang','stall') order by cycle desc limit 25"): print(dict(r))
PY
