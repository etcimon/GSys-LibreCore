python3 - <<'PY'
import sqlite3
c=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for r in c.execute("select id,argv from run where id in (107,122)"): print(r[0], r[1][-400:])
print([r[1] for r in c.execute("pragma table_info(event)")])
for r in c.execute("select e.name, count(*) from event v join etype e on e.id=v.etype where v.run=107 group by 1"): print(r)
PY
