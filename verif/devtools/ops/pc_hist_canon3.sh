python3 - <<'PY'
import sqlite3,collections
c=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
rid=c.execute('select id from run where tag=?',('hyp8-bootwitness-camref-canonical2500r',)).fetchone()[0]
rows=c.execute('select pc,count(*) from pc_sample where run_id=? and cycle>=565000000 group by pc order by count(*) desc limit 40',(rid,)).fetchall()
print('top pcs since 565m')
for pc,n in rows:print(pc,n)
print('entropy syms')
for row in c.execute("select distinct image,hex(addr),size,name from symbol where name like '%jent%' or name like '%sha3%' or name like '%keccak%' or name like '%entropy%' order by addr limit 100").fetchall():print(row)
PY
