import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for tag in ['hyp8-bootwitness-camref-openwrtinitzrone800','hyp8-bootwitness-camref-openwrtblshzrone500']:
 row=con.execute('select id,last_cycle from run where tag=?',(tag,)).fetchone();print('===',tag,row)
 if row:
  pats=['%smp: Brought up%','%clocksource: jiffies%','%NET:%','%Switched to clocksource%','%initramfs%','%Run /init%']
  for pat in pats:
   x=con.execute('select cycle,text from uart where run_id=? and text like ? order by cycle limit 1',(row[0],pat)).fetchone()
   if x: print(x[0],x[1])
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
