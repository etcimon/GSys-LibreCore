import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
tag='hyp8-osbi-scalar-r127m'
print('run',list(db.execute('select id,tag,test,verdict,last_cycle from run where tag=?',(tag,))))
print('counts',list(db.execute('select count(*) from uart u join run r on r.id=u.run_id where r.tag=?',(tag,))))
q="""select u.cycle,u.line_no,substr(u.text,1,180) from uart u join run r on r.id=u.run_id where r.tag=? and (u.text like '%Memory:%' or u.text like '%SLUB:%' or u.text like '%clocksource:%' or u.text like '%printk: console%' or u.text like '%smp:%' or u.text like '%NET:%' or u.text like '%initramfs%' or u.text like '%Freeing unused%' or u.text like '%Run /init%' or u.text like '%procd%' or u.text like '%press Enter%' or u.text like '%can''t access tty%' or u.text like '%random:%') order by u.line_no"""
for row in db.execute(q,(tag,)): print(*row,sep='|')
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
