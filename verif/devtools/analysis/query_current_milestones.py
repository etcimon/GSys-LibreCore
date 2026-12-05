import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
tags=['hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-openwrtblshzrone500','hyp8-bootwitness-camref-openwrtinitzrone800']
patterns=['%Linux version%','%Memory:%','%SLUB:%','%clocksource: jiffies%','%Switched to clocksource%','%Freeing initrd%','%Run /init%','%init process%','%Please press Enter%',"%can't access tty%"]
for tag in tags:
 row=con.execute('select id,last_cycle,verdict from run where tag=?',(tag,)).fetchone();print('===',tag,row)
 if not row: continue
 seen=set()
 for pat in patterns:
  for cyc,text in con.execute('select cycle,text from uart where run_id=? and text like ? order by cycle limit 4',(row[0],pat)):
   key=(pat,cyc,text)
   if key not in seen: print(cyc,repr(text));seen.add(key)
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()
