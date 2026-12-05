python3 - <<'PY'
import sqlite3
c=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
print([r[1] for r in c.execute("pragma table_info(rvfi)")])
print([r[1] for r in c.execute("pragma table_info(census)")])
cols=[r[1] for r in c.execute("pragma table_info(rvfi)")]
rid='run_id' if 'run_id' in cols else 'run'
cyc='cycle' if 'cycle' in cols else None
print(c.execute(f"select count(*), min({cyc}), max({cyc}) from rvfi where {rid}=107").fetchall())
for r in c.execute(f"select hart, count(*), max({cyc}) from rvfi where {rid}=107 group by hart"): print(r)
for r in c.execute(f"select * from rvfi where {rid}=107 order by {cyc} desc limit 6"): print(r)
PY
