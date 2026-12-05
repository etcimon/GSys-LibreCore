import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote=r'''
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite');cur=con.cursor()
for tag in ['hyp8-osbi-scalar-r127m','hyp8-bootwitness-camref-canonical2500r']:
 rid=cur.execute('select id from run where tag=? order by id desc limit 1',(tag,)).fetchone()[0]
 print('TAG',tag)
 for pat in ['8021q','clk: Disabling unused','Freeing unused kernel image','Run /init','job control']:
  x=cur.execute('select cycle,text from uart where run_id=? and text like ? order by cycle limit 1',(rid,'%'+pat+'%')).fetchone()
  print(pat,x[0] if x else None,(x[1].strip()[:80] if x else ''))
'''
enc=base64.b64encode(remote.encode()).decode();r=th.Remote(th.HOST);r.start_master();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()
