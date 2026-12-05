import sys,base64,re
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
TAG=sys.argv[1] if len(sys.argv)>1 else 'hyp8-bootwitness-camref-canonical2500r'
N=int(sys.argv[2]) if len(sys.argv)>2 else 4
remote='''
import sqlite3
tag=TAGREP
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
rows=con.execute("select c.cycle,c.detail from census c join run r on c.run_id=r.id where r.tag=? order by c.cycle limit 100000",(tag,)).fetchall()
for cyc,d in rows: print('ROW',cyc,repr(d))
'''.replace('TAGREP',repr(TAG))
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>/dev/null',capture=True,check=False,timeout=25);r.close()
rows=[]
for line in p.stdout.splitlines():
 if not line.startswith('ROW '):continue
 cyc_s,rep=line[4:].split(' ',1);cyc=int(cyc_s)
 try:d=eval(rep,{}, {})
 except Exception:continue
 rows.append((cyc,d))
print('tag',TAG,'samples',len(rows))
if len(rows)<2:raise SystemExit(0)
def nums(d,prefix,body):
 m=re.search(prefix+r'((?: [a-z]+=\d+)+)',d)
 if not m:return {}
 return {k:int(v) for k,v in re.findall(r'([a-z]+)=(\d+)',m.group(1))}
def one(d,key):
 m=re.search(r'\b'+re.escape(key)+r'=(\d+)',d);return int(m.group(1)) if m else 0
print('last intervals (cycle window, ipc, percent of window): empty notissued(ld/st/alu/br) inflight(ld/st/alu/br) held(st_sb/oth)')
for (c0,d0),(c1,d1) in list(zip(rows,rows[1:]))[-N:]:
 dt=c1-c0;ret=one(d1,'ret')-one(d0,'ret')
 def delta_cat(name):
  a=nums(d0,name+r' ',name);b=nums(d1,name+r' ',name)
  # simpler: locate section explicitly
  def sec(x):
   m=re.search(re.escape(name)+r'((?: [a-z]+=\d+)+)',x);return {k:int(v) for k,v in re.findall(r'([a-z]+)=(\d+)',m.group(1) or '')} if m else {}
  a=sec(d0);b=sec(d1);return {k:b.get(k,0)-a.get(k,0) for k in b}
 ni=delta_cat('notissued');inf=delta_cat('inflight')
 empty=one(d1,'empty')-one(d0,'empty');st=one(d1,'st_sb')-one(d0,'st_sb');oth=one(d1,'oth')-one(d0,'oth')
 def pc(x):return round(100*x/dt,1)
 print(f'{c0/1e6:.1f}-{c1/1e6:.1f}M ipc={ret/dt:.3f} empty={pc(empty)} ni(ld/st/alu/br)={pc(ni.get("ld",0))}/{pc(ni.get("st",0))}/{pc(ni.get("alu",0))}/{pc(ni.get("br",0))} inflight(ld/st/alu/br)={pc(inf.get("ld",0))}/{pc(inf.get("st",0))}/{pc(inf.get("alu",0))}/{pc(inf.get("br",0))} held(st/oth)={pc(st)}/{pc(oth)}')
