python3 - <<'PY'
import sqlite3,re
p='/opt/testharness/tracedb/hyp8-trace.sqlite'; db=sqlite3.connect(p)
for rid,tag in [(642,'old-fast'),(677,'all3')]:
 rows=[]
 for cycle,raw in db.execute("select cycle,raw from event where run_id=? and etype='progress.cycprog' order by cycle",(rid,)):
  if 'gen_core[0]' in raw and 'hart=0 ' in raw:
   m=re.search(r'cyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)',raw)
   if m: rows.append((int(m.group(1)),int(m.group(2)),m.group(3)))
 print(tag,[(c,r,pc) for c,r,pc in rows if 7000000<=c<=10000000])
PY
