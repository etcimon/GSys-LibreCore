import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

remote_py = r'''
import sqlite3, re
p='/opt/testharness/tracedb/hyp8-trace.sqlite'
db=sqlite3.connect(p)
db.row_factory=sqlite3.Row
print('--- census schema-like rows ---')
for row in db.execute("select run_id,cycle,hart,kind,ret,ipc,flush_cyc,lu_replay,mem_viol,ldbuf_full,substr(detail,1,420) detail from census where run_id=704 order by cycle,hart,kind limit 80"):
    print(dict(row))
print('--- census milestones run704 ---')
for row in db.execute("select cycle,hart,kind,ret,ipc,substr(detail,1,360) detail from census where run_id=704 and kind='mem' order by cycle"):
    print(dict(row))
print('--- event classes run704 ---')
for row in db.execute("select class,etype,count(*) n,min(cycle) minc,max(cycle) maxc from event where run_id=704 group by class,etype order by n desc limit 40"):
    print(dict(row))
print('--- uart tail milestones run704 ---')
for row in db.execute("select line_no,cycle,text from uart where run_id=704 and (text like '%OpenSBI%' or text like '%Linux version%' or text like '%Oops%' or text like '%panic%' or text like '%login%' or text like '%G6LC%' or text like '%BUG%' or text like '%WARNING%') order by line_no desc limit 40"):
    print(dict(row))
print('--- pc hotspots run704 ---')
for row in db.execute("select pc,region,count(*) n,min(cycle) minc,max(cycle) maxc from pc_sample where run_id=704 group by pc,region order by n desc limit 30"):
    print(dict(row))
db.close()
'''

r = th.Remote(th.HOST)
r.start_master()
script = "python3 <<'PY'\n" + remote_py + "\nPY"
p = r.run(script, check=False, capture=True, timeout=60)
print(p.stdout)
print(p.stderr)
r.close()
