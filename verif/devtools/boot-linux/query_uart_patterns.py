import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
TAG=sys.argv[1]
pats=sys.argv[2:]
lines=['import sqlite3','con=sqlite3.connect("/opt/testharness/tracedb/hyp8-trace.sqlite")',f'rows=con.execute("select u.cycle,u.text from uart u join run r on u.run_id=r.id where r.tag={TAG!r} order by u.line_no").fetchall()']
for pat in pats:
 lines.append(f'print({pat!r},[(c,t.strip()) for c,t in rows if {pat.lower()!r} in t.lower()][-5:])')
remote='\n'.join(lines)
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>/dev/null',capture=True,check=False,timeout=25);print(p.stdout);r.close()
