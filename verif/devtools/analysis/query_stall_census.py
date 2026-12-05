import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r"""
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite');cur=con.cursor()
for tag in ['hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-openwrtinitxrd64-800','hyp8-bootwitness-camref-openwrtinitxrdl7-800']:
 rid=cur.execute('select id from run where tag=?',(tag,)).fetchone()[0]
 print('TAG',tag)
 print('count',cur.execute('select count(*) from census where run_id=?',(rid,)).fetchone())
 for row in cur.execute('select cycle,ret,ipc,flush_cyc,lu_replay,mem_viol,ldbuf_full,substr(detail,1,240) from census where run_id=? order by cycle desc limit 4',(rid,)):print(row)
"""
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()
