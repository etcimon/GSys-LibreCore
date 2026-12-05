python3 - <<'PY'
import sqlite3
p='/opt/testharness/tracedb/hyp8-trace.sqlite'
db=sqlite3.connect(p); db.row_factory=sqlite3.Row
print('DB run summary for witness/boot-like rows')
rows=list(db.execute("""
select r.id,r.tag,r.test,r.kind,r.last_cycle,r.log_bytes,r.verdict,r.budget,
 (select count(*) from uart u where u.run_id=r.id) uart_n,
 (select max(c.cycle) from census c where c.run_id=r.id) max_census,
 (select max(e.cycle) from event e where e.run_id=r.id) max_event,
 (select group_concat(distinct e.class) from event e where e.run_id=r.id) classes
from run r
where lower(r.tag||' '||r.test) like '%boot%' or lower(r.tag) like '%witness%' or lower(r.tag) like '%openwrt%' or lower(r.tag) like '%linux%'
order by r.id desc limit 160
"""))
print('nrows',len(rows))
for r in rows:
 print(dict(r))
PY
