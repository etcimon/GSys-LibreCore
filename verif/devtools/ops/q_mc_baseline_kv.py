import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd = """python3 - <<'Q'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for rid in (499,601,628):
 print('---run',rid)
 for row in db.execute('SELECT key,value FROM kv WHERE run_id=? ORDER BY key',(rid,)):
  print(row)
Q"""
p=r.run(cmd,check=False,capture=True,timeout=40)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-500:])
r.close()
