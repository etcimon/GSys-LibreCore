import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r"""
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
cur=con.cursor();rid=cur.execute('select id from run where tag="hyp8-osbi-scalar-r127m"').fetchone()[0]
for row in cur.execute('select cycle,text from uart where run_id=? and cycle>=1425000000 and cycle<=1538000000 order by cycle,line_no',(rid,)):
 print(row[0],row[1][:220])
"""
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()
