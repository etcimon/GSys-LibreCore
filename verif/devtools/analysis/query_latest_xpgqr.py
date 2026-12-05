import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote_code=r'''
import sqlite3
DB='/opt/testharness/tracedb/hyp8-trace.sqlite'
db=sqlite3.connect(DB); db.row_factory=sqlite3.Row
print('LATEST_RUNS')
for r in db.execute("select id,tag,test,verdict,last_cycle from run where tag like '%xpgqr%' order by id desc limit 10"):
 print(dict(r))
print('TABLES')
for r in db.execute("select name from sqlite_master where type='table' order by name"):
 print(r[0])
print('KV_KEYS_SAMPLE')
try:
 for r in db.execute("select distinct key from kv where run_id in (select id from run where tag='mc-directed-l3pf4xpgqr-t1') order by key limit 100"):
  print(r[0])
except Exception as e: print('kverr',e)
'''
b64=base64.b64encode(remote_code.encode()).decode()
r=th.Remote(th.HOST); r.start_master()
p=r.run('printf %s '+b64+' | base64 -d >/tmp/qx.py && python3 /tmp/qx.py',check=False,capture=True,timeout=40)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-1000:])
r.close()
