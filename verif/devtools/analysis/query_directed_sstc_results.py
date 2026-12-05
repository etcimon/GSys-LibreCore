import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote=r'''
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
print('tags')
for row in con.execute("select id,tag,test,verdict,last_cycle from run where tag like '%camref-directed%' or tag like '%sstc%' order by id desc limit 40"):
 print(row)
print('events sample')
for row in con.execute("select r.tag,e.cycle,e.class,e.raw from event e join run r on e.run_id=r.id where r.tag like '%camref-directed%' and (e.text like '%sstc%' or e.text like '%PASS%' or e.text like '%FAIL%') order by e.id desc limit 30"):
 print(row)
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>/dev/null',capture=True,check=False,timeout=20);print(p.stdout);r.close()
