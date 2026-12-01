import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
import sqlite3,json
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
rows=con.execute("select c.cycle,c.ret,c.ipc,c.flush_cyc,c.lu_replay,c.ldbuf_full,c.detail from census c join run r on c.run_id=r.id where r.tag='hyp8-bootwitness-camref-canonical2500r' order by c.cycle desc limit 5").fetchall()
print('rows',len(rows))
for row in rows:
 print('cycle',row[0],'ret',row[1],'ipc',row[2],'flush',row[3],'lureplay',row[4],'ldbuf',row[5])
 try:
  d=json.loads(row[6] or '{}')
  items=sorted(((k,v) for k,v in d.items() if isinstance(v,(int,float)) and v),key=lambda x:x[1],reverse=True)
  print('detail',items[:12])
 except Exception as e: print('detailraw',str(row[6])[:200])
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
