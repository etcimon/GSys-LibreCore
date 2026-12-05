import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd="""python3 -c "import sqlite3; db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite'); print('\\n'.join(map(str,db.execute(\\\"select id,tag,test,kind,last_cycle,verdict from run where tag like '%l3pf%' order by id desc limit 12\\\").fetchall())))\""""
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-400:])
r.close()
