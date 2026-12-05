import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
print('runs')
for row in db.execute("select id,tag,test,verdict,last_cycle from run where tag like '%openwrt64sbi1m%' order by id desc limit 10"): print(row)
print('uartcount')
for row in db.execute("select r.tag,count(*) from uart u join run r on r.id=u.run_id where r.tag like '%openwrt64sbi1m%' group by r.tag"): print(row)
print('milestones')
q="select r.tag,u.cycle,substr(u.text,1,110) from uart u join run r on r.id=u.run_id where r.tag like '%openwrt64sbi1m%' and (u.text like '%Memory:%' or u.text like '%SLUB:%' or u.text like '%smp:%' or u.text like '%clocksource:%' or u.text like '%NET:%' or u.text like '%printk: console%') order by r.tag,u.line_no limit 80"
for row in db.execute(q): print(*row,sep='|')
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
