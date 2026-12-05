python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-storamic-ckpt-boot-t1 hyp8-storamic-ckpt-mh-t1 hyp8-storamic-csrfix-ckpt-boot-t1 2>&1
python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
print('RUNS')
for r in db.execute("select id,tag,test,verdict,last_cycle,model_sha from run where tag like 'hyp8-storamic%' order by tag,test"):
 print(r)
print('STORAMIC_EVENTS')
for r in db.execute("select r.tag,e.cycle,e.etype,substr(e.aux,1,100) from event e join run r on r.id=e.run_id where e.class='storamic' order by r.tag,e.cycle limit 30"):
 print(r)
print('ASSERTS')
for r in db.execute("select r.tag,r.test,e.cycle,e.etype,substr(e.detail,1,120) from event e join run r on r.id=e.run_id where r.tag like 'hyp8-storamic%' and e.class='assert' order by r.tag,e.cycle limit 20"):
 print(r)
PY
