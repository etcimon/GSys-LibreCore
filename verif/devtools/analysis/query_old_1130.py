import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r"""
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
cur=con.cursor();rid=cur.execute('select id from run where tag="hyp8-osbi-scalar-r127m"').fetchone()[0]
for lo,hi in [(1120000000,1140000000),(1140000000,1160000000),(1160000000,1180000000),(1180000000,1200000000),(1200000000,1250000000),(1250000000,1300000000),(1300000000,1360000000)]:
 rows=cur.execute('select pc,count(*) c from pc_sample where run_id=? and cycle>=? and cycle<? group by pc order by c desc limit 4',(rid,lo,hi)).fetchall()
 print(lo//1000000,hi//1000000,rows)
"""
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()
