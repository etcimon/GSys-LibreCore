import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
tag=sys.argv[1] if len(sys.argv)>1 else 'smokes-squashfix3-t1'
r=th.Remote(th.HOST); r.start_master()
try:
    remote_py = """import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for row in db.execute('select tag,test,verdict,last_cycle from run where tag=? order by test',("""+repr(tag)+""",)): print(row)
print('count',db.execute('select count(*) from run').fetchone()[0])
"""
    enc=base64.b64encode(remote_py.encode()).decode()
    p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=20)
    print(p.stdout)
    if p.stderr: print('STDERR',p.stderr[-300:])
finally:r.close()
