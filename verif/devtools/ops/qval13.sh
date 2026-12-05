echo mini1; grep cycprog /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfixmini64-200/output/run-hyp8.log 2>/dev/null|tail -1; tail -3 /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfixmini64-200/output/exact-watch.log 2>/dev/null
echo mini2; grep cycprog /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfix2mini64-200/output/run-hyp8.log 2>/dev/null|tail -1; tail -3 /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfix2mini64-200/output/exact-watch.log 2>/dev/null
echo canon; python3 - <<'PY'
import sqlite3
c=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for t in ['hyp8-bootwitness-camref-stqloopfixmini64-200','hyp8-bootwitness-camref-stqloopfix2mini64-200','hyp8-bootwitness-camref-canonical2500r']:
 print(t,c.execute('select last_cycle,verdict from run where tag=?',(t,)).fetchone())
PY
