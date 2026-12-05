python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-bootwitness-camref-stqloopfixmini64-200 2>&1 | tail -2
python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
tags=['hyp8-bootwitness-camref-openwrtblshzmini64-500','hyp8-bootwitness-camref-stqloopfixmini64-200']
ids={t:db.execute('select id from run where tag=?',(t,)).fetchone()[0] for t in tags}
print(ids)
for cyc in [50000,100000,150000,200000,250000,300000,350000,400000,450000,500000,550000]:
 vals=[]
 for t in tags:
  r=db.execute('select retired,pc from pc_sample where run_id=? and cycle=?',(ids[t],cyc)).fetchone()
  vals.append(r)
 print(cyc,vals,'same' if vals[0]==vals[1] and vals[0] else '')
PY
