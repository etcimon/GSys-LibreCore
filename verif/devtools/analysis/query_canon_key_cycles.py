import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
cur=con.cursor()
tag='hyp8-bootwitness-camref-canonical2500r'
try:
 rows=cur.execute("select name from sqlite_master where type='table'").fetchall();print('tables',rows[:20])
except Exception as e: print(e)
for pat in ['%Unpacking initramfs%','%Freeing initrd%','%NET: Registered PF_INET%','%Memory:%','%SLUB%']:
 print('PAT',pat)
 try:
  for row in cur.execute('select u.cycle,substr(u.text,1,130) from uart u join run r on r.id=u.run_id where r.tag=? and u.text like ? order by u.cycle limit 3',(tag,pat)):print(row)
 except Exception as e:
  print('err1',e)
  try:
   for row in cur.execute('select u.cycle,substr(u.text,1,130) from uart u join run r on r.id=u.run_id where r.tag=? and u.text like ? order by u.cycle limit 3',(tag,pat)):print(row)
  except Exception as e2:print('err2',e2)
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
