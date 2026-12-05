python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite hyp8-witness-zicclsm-all3 2>&1 | tail -20
python3 - <<'PY'
import sqlite3,re
p='/opt/testharness/tracedb/hyp8-trace.sqlite'; db=sqlite3.connect(p); db.row_factory=sqlite3.Row
for tag in ['hyp8-witness-zicclsm-all3','hyp8-witness-fast-openwrt']:
 r=db.execute('select id,last_cycle,log_bytes from run where tag=? and test="boot"',(tag,)).fetchone(); print('RUN',tag,dict(r))
 rows=[]
 for e in db.execute("select cycle,raw from event where run_id=? and etype='progress.cycprog' order by cycle",(r['id'],)):
  raw=e['raw']
  if 'gen_core[0]' in raw and 'hart=0 ' in raw:
   m=re.search(r'cyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)',raw)
   if m: rows.append((int(m.group(1)),int(m.group(2)),m.group(3)))
 print(' bootprog',rows[-10:])
 print(' uart',list(db.execute('select cycle,text from uart where run_id=? order by line_no',(r['id'],))))
 print(' hangs',[(x['cycle'],x['pc'],x['etype']) for x in db.execute("select cycle,pc,etype from event where run_id=? and class='hang' order by cycle",(r['id'],))][-12:])
PY
