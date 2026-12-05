import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r"""
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
cur=con.cursor();rid=cur.execute('select id from run where tag="hyp8-osbi-scalar-r127m"').fetchone()[0]
for lo in range(500000000,1500000000,100000000):
 rows=cur.execute('select pc,count(*) c from pc_sample where run_id=? and cycle>=? and cycle<? group by pc order by c desc limit 6',(rid,lo,lo+100000000)).fetchall()
 total=cur.execute('select count(*) from pc_sample where run_id=? and cycle>=? and cycle<?',(rid,lo,lo+100000000)).fetchone()[0]
 print(lo//1000000,total,rows)
"""
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=25);print(p.stdout);r.close()
