import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
import base64
remote_code=r'''
import sqlite3,re
DB='/opt/testharness/tracedb/hyp8-trace.sqlite'
db=sqlite3.connect(DB); db.row_factory=sqlite3.Row
for rid,label in [(725,'PF4'),(740,'XPG'),(753,'XPGQ')]:
 rows=list(db.execute("select cycle,raw from event where run_id=? and etype='progress.cycprog' and hart=0 order by cycle",(rid,)))
 # fallback: parse all and choose core0/hart0 raw
 vals=[]
 for r in rows:
  raw=r['raw'] or ''
  m=re.search(r'retired=(\d+)',raw)
  if m and ('hart=0' in raw or 'gen_core[0]' in raw): vals.append((r['cycle'],int(m.group(1))))
 if not vals:
  for r in rows:
   m=re.search(r'retired=(\d+)',r['raw'] or '')
   if m: vals.append((r['cycle'],int(m.group(1))))
 print('RUN',rid,label,'n',len(vals))
 print(' '.join(f'{c//1000}k:{v}' for c,v in vals))
# compare common checkpoints
data={}
for rid,label in [(725,'PF4'),(740,'XPG'),(753,'XPGQ')]:
 rows=list(db.execute("select cycle,raw from event where run_id=? and etype='progress.cycprog' order by cycle",(rid,)))
 vals=[]
 for r in rows:
  raw=r['raw'] or ''
  m=re.search(r'retired=(\d+)',raw)
  if m and ('hart=0' in raw or 'gen_core[0]' in raw): vals.append((r['cycle'],int(m.group(1))))
 data[label]=dict(vals)
print('DIFF_XPG_MINUS_PF4_RET')
for c in sorted(set(data.get('PF4',{})) & set(data.get('XPG',{}))):
 print(c,data['XPG'][c]-data['PF4'][c])
'''
b64=base64.b64encode(remote_code.encode()).decode()
r=th.Remote(th.HOST); r.start_master()
p=r.run('printf %s '+b64+' | base64 -d >/tmp/scanprog.py && python3 /tmp/scanprog.py',check=False,capture=True,timeout=40)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-1000:])
r.close()
