import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd=r"""python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
print('tables')
for row in db.execute("select name,sql from sqlite_master where type='table' order by name"):
 print(row[0], row[1][:500].replace('
',' '))
PY"""
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout[:8000])
r.close()
