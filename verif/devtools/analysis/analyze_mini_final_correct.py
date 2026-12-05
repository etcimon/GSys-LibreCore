import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote=r'''
import sqlite3,subprocess,bisect,collections
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite');cur=con.cursor()
tag='hyp8-bootwitness-camref-openwrtblshzmini64-500'
row=cur.execute('select id,last_cycle,verdict from run where tag=?',(tag,)).fetchone();print('run',row)
rid=row[0]
print('uart tail')
for x in cur.execute('select cycle,text from uart where run_id=? order by line_no desc limit 20',(rid,)).fetchall()[::-1]:print(x[0],repr(x[1][:150]))
print('pc tail raw')
for x in cur.execute('select cycle,pc,priv,region from pc_sample where run_id=? order by cycle desc limit 80',(rid,)).fetchall()[::-1]:print(x)
'''
enc=base64.b64encode(remote.encode()).decode();r=th.Remote(th.HOST);r.start_master();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=25);print(p.stdout);r.close()
