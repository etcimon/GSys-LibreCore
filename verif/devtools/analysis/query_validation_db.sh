python3 - <<'PY'
import sqlite3
c=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for t in ['hyp8-bootwitness-camref-stqloopfixmini64-200','hyp8-bootwitness-camref-stqloopfix2mini64-200','hyp8-bootwitness-camref-canonical2500r']:
 print(t,c.execute('select last_cycle,verdict,ingested_utc from run where tag=?',(t,)).fetchone())
PY
