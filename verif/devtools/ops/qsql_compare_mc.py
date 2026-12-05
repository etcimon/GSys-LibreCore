import sys
sys.path.insert(0, '.devin-tmp')
from qsql_helper import run_remote_py

code = r'''
import sqlite3, re
DB='/opt/testharness/tracedb/hyp8-trace.sqlite'
db=sqlite3.connect(DB); db.row_factory=sqlite3.Row

def rows(sql,args=()): return list(db.execute(sql,args))
def one(sql,args=()):
 r=rows(sql,args); return r[0] if r else None

def n(x):
 try: return int(x or 0)
 except Exception: return 0

def parse_detail(s):
 out={}
 for part in (s or '').split():
  if '=' in part:
   k,v=part.split('=',1)
   try: out[k]=int(v)
   except Exception: out[k]=v
 return out

def show_run(rid):
 r=one('select * from run where id=?',(rid,))
 print('\nRUN',rid,dict(r) if r else None)
 if not r: return
 print('KV cache/pf/hub')
 for k in rows("select section,key,value from kv where run_id=? and (key like 'l3_%' or key like 'l2_%' or key like 'hub_%' or key in ('cycles','pass','result')) order by section,key",(rid,)):
  print(' ',k['section'],k['key'],k['value'])
 cs=rows('select * from census where run_id=? order by cycle desc, hart limit 12',(rid,))
 print('CENSUS latest rows',len(cs))
 for c in cs[:8]:
  d=parse_detail(c['detail'])
  keys=['empty','notissued','inflight','held','alu','br','ld','st','st_sb','oth','mul','div','csr','fpu']
  print(' cyc',c['cycle'],'h',c['hart'],'ret',c['ret'],'ipc',c['ipc'],'flush',c['flush_cyc'],'lur',c['lu_replay'],'mv',c['mem_viol'],'ldbf',c['ldbuf_full'],'detail', {k:d.get(k,0) for k in keys if k in d}, 'raw', (c['detail'] or '')[:180])
 print('event counts')
 for e in rows('select class,etype,count(*) n,min(cycle) minc,max(cycle) maxc from event where run_id=? group by class,etype order by n desc limit 20',(rid,)):
  print(' ',dict(e))

print('SCAN COMPARISON')
for rid in [499,719]: show_run(rid)
print('\nWRITE_READ COMPARISON')
for rid in [601,707,715]: show_run(rid)

print('\nSCAN census final by hart')
for rid in [499,719]:
 print('run',rid)
 for c in rows('select hart,max(cycle) mc,max(ret) mr,sum(flush_cyc) sf,sum(lu_replay) slr,sum(mem_viol) smv,sum(ldbuf_full) sldb,count(*) rows from census where run_id=? group by hart order by hart',(rid,)):
  print(' ',dict(c))

print('\nSCAN census detail aggregate selected rows')
for rid in [499,719]:
 print('run',rid)
 agg={}
 cnt=0
 for c in rows('select detail from census where run_id=?',(rid,)):
  cnt+=1
  for k,v in parse_detail(c['detail']).items():
   if isinstance(v,int): agg[k]=agg.get(k,0)+v
 print(' rows',cnt,'top detail sums',sorted(agg.items(),key=lambda x:-x[1])[:30])
'''
run_remote_py(code, 90)
