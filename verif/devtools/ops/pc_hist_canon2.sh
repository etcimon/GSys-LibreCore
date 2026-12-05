python3 - <<'PY'
import sqlite3,collections
c=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
print('pc schema',c.execute('pragma table_info(pc_sample)').fetchall())
print('sym schema',c.execute('pragma table_info(symbol)').fetchall())
print('run',c.execute('select id,last_cycle from run where tag=?',('hyp8-bootwitness-camref-canonical2500r',)).fetchone())
rid=c.execute('select id from run where tag=?',('hyp8-bootwitness-camref-canonical2500r',)).fetchone()[0]
print('sample row',c.execute('select * from pc_sample where run_id=? limit 1',(rid,)).fetchone())
print('symbols count',c.execute('select count(*) from symbol').fetchone())
print('symbols sample',c.execute('select * from symbol limit 3').fetchall())
PY
