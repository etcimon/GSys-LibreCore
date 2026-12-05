import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

remote_py = r'''
import sqlite3
p='/opt/testharness/tracedb/hyp8-trace.sqlite'
db=sqlite3.connect(p)
db.row_factory=sqlite3.Row
print('--- census cycles present')
for row in db.execute("select run_id,count(*) n,min(cycle) minc,max(cycle) maxc from census where run_id in (703,704) group by run_id"):
 print(dict(row))
print('--- census at/near 2M run704')
for row in db.execute("select cycle,hart,kind,ret,ipc,flush_cyc,lu_replay,mem_viol,ldbuf_full,substr(detail,1,700) detail from census where run_id=704 and cycle<=2000000 order by cycle desc,hart,kind limit 32"):
 print(dict(row))
print('--- census at/near 2M run703')
for row in db.execute("select cycle,hart,kind,ret,ipc,flush_cyc,lu_replay,mem_viol,ldbuf_full,substr(detail,1,700) detail from census where run_id=703 and cycle<=2000000 order by cycle desc,hart,kind limit 32"):
 print(dict(row))
print('--- event classes run704')
for row in db.execute("select class,etype,count(*) n,min(cycle) minc,max(cycle) maxc from event where run_id=704 group by class,etype order by n desc limit 40"):
 print(dict(row))
print('--- pc hotspots run704')
for row in db.execute("select pc,region,count(*) n,min(cycle) minc,max(cycle) maxc from pc_sample where run_id=704 group by pc,region order by n desc limit 30"):
 print(dict(row))
db.close()
'''

r = th.Remote(th.HOST)
r.start_master()
script = "python3 <<'PY'\n" + remote_py + "\nPY"
p = r.run(script, check=False, capture=True, timeout=60)
print(p.stdout)
if p.stderr: print(p.stderr, file=sys.stderr)
r.close()
