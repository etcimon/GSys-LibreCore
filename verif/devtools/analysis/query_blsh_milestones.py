import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for tag in ['hyp8-bootwitness-camref-openwrtblsh300','hyp8-bootwitness-camref-openwrtblsh1ms500']:
 print('===',tag)
 q="""select u.cycle,u.line_no,substr(u.text,1,160) from uart u join run r on r.id=u.run_id where r.tag=? and (u.text like '%Memory:%' or u.text like '%SLUB:%' or u.text like '%clocksource%' or u.text like '%initcall%' or u.text like '%initramfs%' or u.text like '%/bin/sh%' or u.text like '%press Enter%') order by u.line_no limit 40"""
 for x in con.execute(q,(tag,)):print(*x,sep='|')
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
