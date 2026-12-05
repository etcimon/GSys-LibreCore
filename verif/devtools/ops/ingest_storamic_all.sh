python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-storamic-ckpt-boot-t1 hyp8-storamic-ckpt-cold-t1 hyp8-storamic-ckpt-flow-t1 hyp8-storamic-ckpt-mh-t1 hyp8-storamic-ckpt-neg-t1 hyp8-storamic-csrfix-ckpt-boot-t1 hyp8-storamic-csrfix-ckpt-cold-t1 hyp8-storamic-csrfix-ckpt-flow-t1 hyp8-storamic-csrfix-ckpt-mh-t1 hyp8-storamic-csrfix-ckpt-neg-t1 2>&1
python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
print('SUMMARY')
for r in db.execute("select tag,test,verdict,last_cycle from run where tag like 'hyp8-storamic-ckpt-%' or tag like 'hyp8-storamic-csrfix-ckpt-%' order by tag,test"):
 print(*r,sep='|')
print('EVENT_COUNTS')
for r in db.execute("select r.tag,e.class,e.etype,count(*) from event e join run r on r.id=e.run_id where r.tag like 'hyp8-storamic%' group by r.tag,e.class,e.etype order by r.tag,e.class,e.etype"):
 print(*r,sep='|')
PY
