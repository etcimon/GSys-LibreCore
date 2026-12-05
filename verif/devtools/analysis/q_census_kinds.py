import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
sql="SELECT DISTINCT kind FROM census WHERE run_id IN (601,707,712) ORDER BY kind"
r=th.Remote(th.HOST); r.start_master()
remote="""python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for row in db.execute(%r): print(row[0])
PY
""" % sql
p=r.run(remote,check=False,capture=True,timeout=30)
print(p.stdout)
r.close()
