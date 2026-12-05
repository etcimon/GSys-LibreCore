import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

remote_py = r'''
import sqlite3
p='/opt/testharness/tracedb/hyp8-trace.sqlite'
db=sqlite3.connect(p)
db.row_factory=sqlite3.Row
print('--- kv sections/keys run704 ---')
for row in db.execute("select section,key,value from kv where run_id=704 order by section,key limit 200"):
    print(dict(row))
print('--- kv cache/hub runs recent ---')
for row in db.execute("select run_id,section,key,value from kv where run_id in (700,702,703,704) and (section like '%cache%' or section like '%hub%' or key like 'l2_%' or key like 'l3_%' or key like 'hub_%') order by run_id,section,key limit 300"):
    print(dict(row))
print('--- kv section summary recent ---')
for row in db.execute("select run_id,section,count(*) n,group_concat(key,',') keys from kv where run_id in (700,702,703,704) group by run_id,section order by run_id,section"):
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
