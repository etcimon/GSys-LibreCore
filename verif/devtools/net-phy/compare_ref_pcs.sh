python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
ids={t:db.execute('select id from run where tag=?',(t,)).fetchone()[0] for t in ['hyp8-osbi-scalar-r127m','hyp8-bootwitness-camref-canonical2500r']}
for cyc in [50000000,100000000,200000000,500000000,565000000,600000000,800000000,1000000000]:
 vals=[]
 for t,r in ids.items():
  row=db.execute('select pc from pc_sample where run_id=? and cycle=?',(r,cyc)).fetchone()
  vals.append(row[0] if row else '-')
 print(cyc,vals,'same' if vals[0]==vals[1] else 'diff')
PY
