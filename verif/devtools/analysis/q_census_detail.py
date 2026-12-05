import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
sql = """
SELECT run_id, cycle, hart, kind, ret, ipc, flush_cyc, lu_replay, mem_viol, ldbuf_full, detail
FROM census WHERE run_id IN (601,707,712) ORDER BY run_id,cycle DESC,hart LIMIT 40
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
print(p.stdout[-12000:])
if p.stderr: print('STDERR',p.stderr[-500:])
r.close()
