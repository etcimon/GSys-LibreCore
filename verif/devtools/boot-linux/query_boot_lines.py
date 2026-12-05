import base64,sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
script=r'''
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
tag='hyp8-bootwitness-camref-openwrt64sbi1mup'
row=db.execute('select id from run where tag=? order by id desc limit 1',(tag,)).fetchone();rid=row[0]
rows=db.execute('select line_no,cycle,ktime,text from uart where run_id=? order by line_no limit 160',(rid,)).fetchall()
for x in rows:
 if any(s in x[3] for s in ['Memory:','SLUB:','smp:','clocksource:','NET:','DMA:','unaligned','printk: console','bootconsole','Calibrating','pid_max','Mount-cache','Devtmpfs']): print(x)
'''
b64=base64.b64encode(script.encode()).decode();r=th.Remote(th.HOST);r.start_master();p=r.run('printf %s '+b64+' | base64 -d | python3',capture=True,check=False,timeout=30);print(p.stdout);r.close()
