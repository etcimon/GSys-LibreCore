import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite');r=con.execute("select id from run where tag='hyp8-osbi-scalar-r127m'").fetchone()[0]
for pat in ['%Memory:%','%SLUB:%','%clocksource: jiffies%','%console [ttyS0]%','%random:%']:
 print('---',pat)
 for row in con.execute('select cycle,text from uart where run_id=? and text like ? order by cycle limit 8',(r,pat)):
  print(row[0],repr(row[1]))
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
