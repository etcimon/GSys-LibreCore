import sys,base64
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
remote='''
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for tag in ['hyp8-bootwitness-camref-openwrtinitrngj12-800','hyp8-bootwitness-camref-openwrtblshj12-500','hyp8-bootwitness-camref-canonical2500r']:
 print('TAG',tag)
 q="select u.cycle,substr(u.text,1,140) from uart u join run r on r.id=u.run_id where r.tag=? and (u.text like '%crng init done%' or u.text like '%Memory:%' or u.text like '%SLUB:%' or u.text like '%clocksource:%' or u.text like '%Run /init%' or u.text like '%can''t access tty%' or u.text like '%press Enter%') order by u.line_no limit 40"
 for row in db.execute(q,(tag,)):print(*row,sep='|')
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
