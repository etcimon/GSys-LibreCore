import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
cur=con.cursor()
for verdict in ['shell','kernel-error','oracle_ok','wedged']:
 print('VERDICT',verdict)
 for row in cur.execute('select tag,test,last_cycle,verdict,ingested_utc,log_path from run where verdict=? order by ingested_utc desc limit 20',(verdict,)):
  print(row)
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
