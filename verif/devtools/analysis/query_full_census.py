import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r"""
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite');cur=con.cursor()
for tag in ['hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-openwrtinitxrd64-800']:
 rid=cur.execute('select id from run where tag=?',(tag,)).fetchone()[0]
 row=cur.execute('select detail from census where run_id=? order by cycle desc limit 1',(rid,)).fetchone()
 print('TAG',tag);print(row[0] if row else 'none')
"""
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()
