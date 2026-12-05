import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd="python3 - <<'PY2'\nimport sqlite3\ndb=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite'); db.row_factory=sqlite3.Row\nfor row in db.execute(\"select * from event where run_id=740 and etype='progress.cycprog' limit 2\"): print(dict(row))\nPY2"
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout)
r.close()
