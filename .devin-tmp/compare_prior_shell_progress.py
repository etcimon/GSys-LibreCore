import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r"""
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
cur=con.cursor()
for tag in ['hyp8-osbi-scalar-r127m','hyp8-bootwitness-camref-canonical2500r']:
 rid=cur.execute('select id from run where tag=? and test="boot"',(tag,)).fetchone()[0]
 print(tag,'rid',rid,'pcs',cur.execute('select count(*),min(cycle),max(cycle) from pc_sample where run_id=?',(rid,)).fetchone())
 print('sample1090',cur.execute('select cycle,ret,ipc from census where run_id=? and cycle between 1080000000 and 1100000000 order by cycle limit 8',(rid,)).fetchall())
r1=cur.execute('select id from run where tag="hyp8-osbi-scalar-r127m"').fetchone()[0]
r2=cur.execute('select id from run where tag="hyp8-bootwitness-camref-canonical2500r"').fetchone()[0]
rows=cur.execute('''select a.cycle,a.pc,b.pc from pc_sample a join pc_sample b on b.run_id=? and b.cycle=a.cycle where a.run_id=? and a.cycle between 1000000000 and 1130000000 order by a.cycle''',(r2,r1)).fetchall()
print('overlap pc 1.0-1.13b',len(rows),'match',sum(1 for x in rows if x[1]==x[2]),'first',rows[:12])
rows=cur.execute('''select a.cycle,a.ret,b.ret from census a join census b on b.run_id=? and b.cycle=a.cycle where a.run_id=? and a.cycle between 1000000000 and 1130000000 order by a.cycle''',(r2,r1)).fetchall()
print('overlap census',len(rows),'first',rows[:12])
"""
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=25);print(p.stdout);r.close()
