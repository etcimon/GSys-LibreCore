python3 - <<'PY'
import sqlite3
p='/opt/testharness/tracedb/hyp8-trace.sqlite'
db=sqlite3.connect(p)
db.row_factory=sqlite3.Row
print('runs')
for r in db.execute("select id,tag,test,kind,last_cycle,log_bytes,verdict,budget from run where tag like 'hyp8-witness-zicclsm%' order by id"):
 print(dict(r))
print('per-run census max')
for r in db.execute("select r.tag,c.run_id,max(c.cycle) mc,count(*) n,sum(case when c.cycle>=14500000 then 1 else 0 end) past_frontier from census c join run r on r.id=c.run_id where r.tag like 'hyp8-witness-zicclsm%' group by c.run_id"):
 print(dict(r))
print('boot/core0 census')
for row in db.execute("select r.tag,c.cycle,c.hart,c.ret,c.ipc from census c join run r on r.id=c.run_id where r.tag like 'hyp8-witness-zicclsm%' and c.run_id in (select id from run where tag like 'hyp8-witness-zicclsm%') and c.hart=0 order by r.tag,c.cycle"):
 print(dict(row))
print('uart counts')
for r in db.execute("select r.tag,count(*) n,max(cycle) mc from uart u join run r on r.id=u.run_id where r.tag like 'hyp8-witness-zicclsm%' group by r.tag"):
 print(dict(r))
print('event classes')
for r in db.execute("select r.tag,e.class,e.etype,count(*) n,max(e.cycle) mc from event e join run r on r.id=e.run_id where r.tag like 'hyp8-witness-zicclsm%' group by r.tag,e.class,e.etype order by r.tag,n desc limit 80"):
 print(dict(r))
PY
