import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
tag=sys.argv[1] if len(sys.argv)>1 else 'hyp8-bootwitness-camref-openwrtinitxrdl7-800'
r=th.Remote(th.HOST);r.start_master()
remote=f'''
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
rid=con.execute('select id from run where tag=?',({tag!r},)).fetchone()[0]
for row in con.execute('select cycle,detail from census where run_id=? order by cycle desc limit 2',(rid,)):
 print('ROW',row[0]);print(row[1])
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
