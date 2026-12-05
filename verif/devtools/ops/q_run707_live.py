import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

r=th.Remote(th.HOST); r.start_master()
cmd = """python3 - <<'Q'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for row in db.execute("SELECT etype,count(*),min(cycle),max(cycle) FROM event WHERE run_id=707 GROUP BY etype ORDER BY count(*) DESC LIMIT 20"):
 print(row)
print('---kv')
for row in db.execute("SELECT key,value FROM kv WHERE run_id=707 ORDER BY key LIMIT 80"):
 print(row)
Q"""
p=r.run(cmd,check=False,capture=True,timeout=40)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-500:])
r.close()
