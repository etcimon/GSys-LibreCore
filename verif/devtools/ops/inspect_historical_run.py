import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
print('tables',con.execute("select name from sqlite_master where type='table'").fetchall())
for t in ['run','event','uart']:
 print(t,con.execute('pragma table_info('+t+')').fetchall())
print('runrow')
for row in con.execute("select * from run where tag='hyp8-osbi-scalar-r127m'"):
 print(row)
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
