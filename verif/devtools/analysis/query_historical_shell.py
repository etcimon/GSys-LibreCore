import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
q="select r.tag,u.cycle,u.line_no,substr(u.text,1,130) from uart u join run r on r.id=u.run_id where u.text like '%press Enter%' or u.text like '%Console is alive%' or u.text like '%can''t access tty%' order by u.cycle limit 100"
try:
 rows=list(db.execute(q))
except Exception as e:
 print('query error',e);rows=[]
for row in rows:print(*row,sep='|')
print('count',len(rows))
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
