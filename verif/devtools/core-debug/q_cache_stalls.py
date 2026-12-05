import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd="""python3 - <<'Q'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for rid in [700,702,703,704,707]:
 print('RUN',rid)
 print('events',db.execute("select etype,count(*) from event where run_id=? group by etype order by count(*) desc limit 12",(rid,)).fetchall())
 print('kvsel',db.execute("select key,value from kv where run_id=? and key in ('l2_hit','l2_miss','l3_hit','l3_miss','l2_rdtrk','l2_hold_r1','l2_hold_r2','l2_wtrk_full','l2_line_hold','hub_aw_hold_other','ar_fire','aw_fire') order by key",(rid,)).fetchall())
 print('stalls',db.execute("select etype,core,addr,aux,count(*) from event where run_id=? and class='stall' group by etype,core,addr,aux limit 12",(rid,)).fetchall())
Q"""
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-400:])
r.close()
