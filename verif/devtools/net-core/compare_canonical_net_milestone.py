import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote=r'''
import sqlite3,re
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite');cur=con.cursor()
for tag in ['hyp8-osbi-scalar-r127m','hyp8-bootwitness-camref-canonical2500r']:
 row=cur.execute('select id,last_cycle,verdict from run where tag=? order by id desc limit 1',(tag,)).fetchone();print('RUN',tag,row)
 if not row:continue
 rid=row[0]
 pats=['SDHCI platform','PF_INET protocol family','PF_INET6','clk: Disabling unused','Freeing unused kernel image','Freeing initrd','Run /init','Run /bin/sh','job control','Please press Enter','procd']
 for pat in pats:
  rows=cur.execute('select cycle,text from uart where run_id=? and text like ? order by cycle limit 3',(rid,'%'+pat+'%')).fetchall()
  print(pat,[(r[0],r[1].strip()[:100]) for r in rows])
'''
enc=base64.b64encode(remote.encode()).decode();r=th.Remote(th.HOST);r.start_master();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()
