import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
code="import sqlite3; c=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite'); print(c.execute('select sql from sqlite_master where name=\'run\'').fetchone()[0]); print('ROWS'); [print(x) for x in c.execute('select * from run order by id desc limit 8')]"
cmd="python3 -c " + repr(code)
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout,end='')
if p.stderr: print('ERR',p.stderr[:500])
r.close()
