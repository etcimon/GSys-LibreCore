f=/opt/testharness/runs/mc-lrscfix-amo-t1/output/mc_za64rs_independence.log
wc -l $f; grep -E "stall-census\] final|mc_verdict|mc_cache|SUCCESS|FAILED" $f | cut -c1-260 | head -14
grep -E "^\[cycprog\]|\[smt" $f | tail -5 | cut -c1-200
python3 - <<'PY'
import sqlite3
c=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
rid=c.execute("select id from run where tag='mc-lrscfix-amo-t1' and test='mc_za64rs_independence'").fetchone()[0]
for r in c.execute("select hart, count(*), min(cycle), max(cycle) from rvfi where run_id=? group by hart",(rid,)): print('rvfi',r)
for r in c.execute("select hart,cycle,pc,insn,mem_addr from rvfi where run_id=? order by cycle desc limit 12",(rid,)): print(r)
PY
