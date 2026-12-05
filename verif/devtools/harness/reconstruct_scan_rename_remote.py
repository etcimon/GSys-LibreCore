import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 remote_py=r'''
import re,os
path='/opt/testharness/runs/hyp8-bootwitness-squashfix3-disptrace/output/run-hyp8.log'
SCAN=0xffffffff80800142
hi=re.compile(r'\[dsp\] t=(\d+) dv=([01][01]) dack=([01][01]) .*?dsbe0=(\d+) dsbe1=(\d+) .*?lane0 pc=([0-9a-f]+)')
al=re.compile(r'\[disp\] alloc c=(\d+) p=(\d+) tid=(\d+) bank=(\d+) ent=(\d+) fu=(\d+) rd=(\d+) prs1=(\d+) prs2=(\d+) prd=(\d+)')
ki=re.compile(r'\[disp\] kill c=(\d+)(?: port=(\d+)| bank=(\d+) ent=(\d+))? tid=(\d+) why=([^ ]+)')
# capture-time scan lane0 observations; use only first line of each capture (cap=1 or first repeated pc group)
h=[]; allocs={}; kills=[]
last=None
for line in open(path,errors='replace'):
 m=hi.search(line)
 if m:
  t=int(m.group(1)); pc=int(m.group(6),16)
  if pc==SCAN:
   key=(t,int(m.group(4)),int(m.group(5)))
   # repeated stall lines share same dsbe ids; keep first only when id pair changes or ack line appears
   rec=(t,int(m.group(4)),int(m.group(5)),m.group(3))
   if last is None or (rec[1],rec[2])!=(last[1],last[2]) or m.group(3)=='11':
    h.append(rec); last=rec
 m=al.search(line)
 if m:
  x=list(map(int,m.groups()))
  a={'c':x[0],'p':x[1],'tid':x[2],'rd':x[6],'prs1':x[7],'prs2':x[8],'prd':x[9]}
  allocs.setdefault((a['tid'],a['rd'],a['p']),[]).append(a)
 m=ki.search(line)
 if m: kills.append((int(m.group(1)),int(m.group(5)),m.group(6)))
print('scan observations',len(h),'alloc keys',len(allocs),'kills',len(kills))
rows=[]
for t,id0,id1,dack in h:
 # scan lane0 should allocate as p0 id0, but use closest rd=9 alloc for either id near t
 cand=[]
 for tid in (id0,id1):
  for (tt,rd,p),arr in allocs.items():
   if tt==tid and rd==9:
    for a in arr:
     if abs(a['c']-t)<=30: cand.append(a)
 if cand:
  a=min(cand,key=lambda z:abs(z['c']-t))
  rows.append((t,id0,id1,a))
print('joined scan allocs',len(rows))
print('last80')
for t,id0,id1,a in rows[-80:]:
 print(t,'ids',id0,id1,'allocc',a['c'],'p',a['p'],'tid',a['tid'],'prs1',a['prs1'],'prd',a['prd'])
print('chain_breaks_in_last200')
prev=None
for t,id0,id1,a in rows[-200:]:
 if prev and a['prs1']!=prev[3]['prd']:
  print('break t',t,'prs1',a['prs1'],'prevprd',prev[3]['prd'],'prevt',prev[0],'tid',a['tid'],'prevtid',prev[3]['tid'],'prd',a['prd'])
 prev=(t,id0,id1,a)
# latest ra allocations near final scan rows
ra=[]
for (tid,rd,p),arr in allocs.items():
 if rd==1:
  ra.extend(arr)
ra.sort(key=lambda x:x['c'])
print('final_scan_ra_context')
for t,id0,id1,a in rows[-20:]:
 recent=[x for x in ra if t-1000<=x['c']<=t]
 same=[x for x in recent if x['prd']==a['prs1']]
 print('scan',t,'src',a['prs1'],'dst',a['prd'],'same_ra_prd_count',len(same),'latest_same',same[-3:],'recent_ra_tail',recent[-5:])
'''
 p=r.run('python3 - <<\'PY2\'\n'+remote_py+'\nPY2',check=False,capture=True,timeout=120)
 print(p.stdout[-16000:])
 if p.stderr: print('STDERR',p.stderr[-500:])
finally:r.close()
