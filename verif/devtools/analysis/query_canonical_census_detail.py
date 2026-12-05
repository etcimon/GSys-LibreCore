import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
import sqlite3,re
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
rows=con.execute("select c.cycle,c.detail from census c join run r on c.run_id=r.id where r.tag='hyp8-bootwitness-camref-canonical2500r' order by c.cycle desc limit 4").fetchall()
for cyc,d in rows:
 print('CYCLE',cyc,'len',len(d or ''))
 print(d)
 print()
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
