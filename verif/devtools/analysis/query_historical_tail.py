import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
q="select u.line_no,u.cycle,substr(u.text,1,220) from uart u join run r on r.id=u.run_id where r.tag='hyp8-osbi-scalar-r127m' and u.line_no>=275 order by u.line_no"
for row in db.execute(q):print(*row,sep='|')
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
