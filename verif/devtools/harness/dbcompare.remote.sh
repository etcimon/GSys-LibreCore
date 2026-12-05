python3 - <<'PY'
import sqlite3,re
p='/opt/testharness/tracedb/hyp8-trace.sqlite'; db=sqlite3.connect(p); db.row_factory=sqlite3.Row
ids=[642,653,654,655,676,672,675]
print(' comparative witness classification')
for rid in ids:
 r=db.execute('select * from run where id=?',(rid,)).fetchone()
 u=list(db.execute('select cycle,text from uart where run_id=? order by line_no',(rid,)))
 hangs=list(db.execute("select cycle,core,pc,aux,etype from event where run_id=? and class='hang' order by cycle",(rid,)))
 th=list(db.execute('select core,hart,retired,last_cycle from thread where run_id=? and hart is not null order by core,hart',(rid,)))
 print('\nRID',rid,r['tag'],'sha',str(r['model_sha'])[:12],'last',r['last_cycle'],'verdict',r['verdict'])
 print(' uart_n',len(u),'lastuart',u[-1] if u else None)
 print(' hang_firstlast',hangs[0] if hangs else None, hangs[-1] if hangs else None)
 print(' hangpcs',sorted(set((h['pc'],h['etype']) for h in hangs)))
 print(' threads',th[:8])
 # boot hart cycprog progression at million cycles if available
 rows=[]
 for e in db.execute("select cycle,raw from event where run_id=? and etype='progress.cycprog' order by cycle",(rid,)):
  raw=e['raw']
  if 'gen_core[0]' in raw and 'hart=0 ' in raw:
   m=re.search(r'cyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)',raw)
   if m: rows.append((int(m.group(1)),int(m.group(2)),m.group(3)))
 if rows:
  print(' bootprog last5',rows[-5:])
  print(' bootprog milestones',[x for x in rows if x[0] in (13000000,14000000,14500000,15000000,20000000,30000000,40000000,49500000)][:20])
PY
