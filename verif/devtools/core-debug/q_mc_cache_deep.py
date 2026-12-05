import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd=r"""python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
ids=(499,601,707,712,715,718,719)
print('RUNS')
for row in db.execute('select id,tag,test,verdict,last_cycle from run where id in (%s) order by id' % ','.join(map(str,ids))): print(row)
print('KEYS scan/write')
for rid in ids:
 rows=list(db.execute('select key,value from kv where run_id=? order by key',(rid,)))
 print('ID',rid,'nkeys',len(rows),' '.join(f'{k}={v}' for k,v in rows if any(x in k for x in ['l2_','l3_','aw_','ar_fire','w_fire','hub_']) or k in ['cycles']))
PY"""
p=r.run(cmd,check=False,capture=True,timeout=60)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-800:])
r.close()
