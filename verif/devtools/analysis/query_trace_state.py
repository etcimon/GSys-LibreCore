import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

remote_py = r'''
import sqlite3
p='/opt/testharness/tracedb/hyp8-trace.sqlite'
db=sqlite3.connect(p)
db.row_factory=sqlite3.Row
for row in db.execute("select name, sql from sqlite_master where type='table' order by name"):
    print('TABLE', row['name'], row['sql'][:500].replace('\n',' '))
print('--- census rows recent ---')
try:
    for row in db.execute("select run_id,test_tag,min(cycle),max(cycle),count(*) n from census group by run_id,test_tag order by max(cycle) desc limit 20"):
        print(tuple(row))
except Exception as e:
    print('ERRCENSUS', e)
print('--- runs ---')
try:
    cols=[r[1] for r in db.execute('pragma table_info(run)')]
    print('run cols', cols)
    for row in db.execute('select * from run order by id desc limit 10'):
        print(tuple(row))
except Exception as e:
    print('ERRRUN', e)
db.close()
'''

r = th.Remote(th.HOST)
r.start_master()
script = "python3 <<'PY'\n" + remote_py + "\nPY"
p = r.run(script, check=False, capture=True, timeout=60)
print(p.stdout)
print(p.stderr)
r.close()
