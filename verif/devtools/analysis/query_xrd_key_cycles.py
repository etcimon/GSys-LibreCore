import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
cur=con.cursor()
for tag in ['hyp8-bootwitness-camref-openwrtinitxrd64-800','hyp8-bootwitness-camref-openwrtinitxrdl7-800']:
 print('TAG',tag)
 for pat in ['%Unpacking initramfs%','%Freeing initrd%','%NET: Registered PF_INET6%','%sdhci: Secure%','%clk: Disabling%','%Run /init%','%press Enter%','%procd%']:
  rows=cur.execute('select u.cycle,substr(u.text,1,120) from uart u join run r on r.id=u.run_id where r.tag=? and u.text like ? order by u.cycle limit 2',(tag,pat)).fetchall()
  print(pat,rows)
 print('pos',cur.execute('select last_cycle,verdict from run where tag=?',(tag,)).fetchall())
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
