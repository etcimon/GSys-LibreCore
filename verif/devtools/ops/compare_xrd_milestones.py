import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote=r'''
import sqlite3
keys=[
 ('linux','Linux version'),('memory','Memory:'),('slub','SLUB:'),('workingset','workingset:'),('squashfs','squashfs:'),('jffs2','jffs2:'),('iosched','io scheduler mq-deadline'),('serial','Serial: 8250'),('ttyS0','ttyS0 at MMIO'),('sdhci','sdhci: Secure Digital'),('inet6','NET: Registered PF_INET6'),('unpack','Unpacking initramfs'),('clk','clk: Disabling unused clocks'),('freeinitrd','Freeing initrd'),('runinit','Run /init'),('procd','procd'),('console','Please press Enter')]
tags=['hyp8-bootwitness-camref-openwrtinitblj12-800','hyp8-bootwitness-camref-openwrtinitxrd64-800','hyp8-bootwitness-camref-openwrtinitxrdl7-800']
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
print('milestone'.ljust(12)+''.join(t.replace('hyp8-bootwitness-camref-openwrt','')[:12].rjust(14) for t in tags))
for key,pat in keys:
 row=[key.ljust(12)]
 for tag in tags:
  r=db.execute('select id from run where tag=?',(tag,)).fetchone()
  val='-'
  if r:
   q=db.execute('select min(cycle) from uart where run_id=? and text like ?',(r[0],'%'+pat+'%')).fetchone()
   if q and q[0] is not None:val=str(q[0])
  row.append(val.rjust(14))
 print(''.join(row))
print('\npositions')
for tag in tags:
 r=db.execute('select last_cycle,verdict from run where tag=?',(tag,)).fetchone();print(tag,r)
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()
