import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
sql = "SELECT section,key,value FROM kv WHERE run_id IN (601,707,712) ORDER BY run_id,section,key"
r=th.Remote(th.HOST); r.start_master()
remote = """python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
sql = %r
for row in db.execute(sql):
 print(' '.join('' if x is None else str(x) for x in row))
PY
""" % sql
p=r.run(remote,check=False,capture=True,timeout=30)
print(p.stdout[-14000:])
if p.stderr: print('STDERR',p.stderr[-500:])
r.close()
