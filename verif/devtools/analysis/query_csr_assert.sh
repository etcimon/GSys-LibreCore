python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
q='''select r.tag,r.test,e.seq,e.cycle,e.aux,e.raw from event e join run r on r.id=e.run_id
where e.class='assert' and e.raw like '%mstatus_d%' order by e.id desc limit 20'''
for row in db.execute(q): print(row)
PY
