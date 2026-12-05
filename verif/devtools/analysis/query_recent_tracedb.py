import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
cur=con.cursor()
print('recent runs')
for row in cur.execute("select tag,test,last_cycle,verdict,ingested_utc from run order by ingested_utc desc limit 30"):
 print(row)
print('verdict counts')
for row in cur.execute("select verdict,count(*) from run group by verdict order by count(*) desc limit 25"):
 print(row)
print('recent faillike')
for row in cur.execute("select tag,test,last_cycle,verdict,ingested_utc from run where verdict like 'fail%' order by ingested_utc desc limit 25"):
 print(row)
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()
