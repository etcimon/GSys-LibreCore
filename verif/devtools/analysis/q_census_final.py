import sys,re
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
sql = """
SELECT run_id,kind,cycle,hart,ret,detail FROM census
WHERE run_id IN (601,707,712) AND kind LIKE 'final%' AND hart=0
ORDER BY run_id,kind
"""
r=th.Remote(th.HOST); r.start_master()
remote = """python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
sql = %r
for row in db.execute(sql):
 print(' | '.join('' if x is None else str(x) for x in row))
PY
""" % sql
p=r.run(remote,check=False,capture=True,timeout=30)
rows=[]
for line in p.stdout.splitlines():
 if ' | ' in line and line[0].isdigit(): rows.append(line)
print('\n'.join(rows[-80:]))
if p.stderr: print('STDERR',p.stderr[-500:])
r.close()
