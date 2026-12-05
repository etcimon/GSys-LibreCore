import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 remote_py=r'''
import re
path='/opt/testharness/runs/hyp8-bootwitness-squashfix3-disptrace/output/run-hyp8.log'
al=re.compile(r'\[disp\] alloc c=(\d+) p=(\d+) tid=(\d+) bank=(\d+) ent=(\d+) fu=(\d+) rd=(\d+) prs1=(\d+) prs2=(\d+) prd=(\d+)')
wb=re.compile(r'\[disp\] wbclr c=(\d+) port=(\d+) tid=(\d+) prd=(\d+) cmt=([01])')
ki=re.compile(r'\[disp\] kill c=(\d+)(?: port=(\d+)| bank=(\d+) ent=(\d+))? tid=(\d+) why=([^ \n]+)')
A=[]; W=[]; K=[]
for line in open(path,errors='replace'):
 m=al.search(line)
 if m:
  x=list(map(int,m.groups())); A.append({'c':x[0],'p':x[1],'tid':x[2],'fu':x[5],'rd':x[6],'prs1':x[7],'prs2':x[8],'prd':x[9]})
 m=wb.search(line)
 if m:
  x=list(map(int,m.groups())); W.append({'c':x[0],'port':x[1],'tid':x[2],'prd':x[3],'cmt':x[4]})
 m=ki.search(line)
 if m: K.append({'c':int(m.group(1)),'tid':int(m.group(5)),'why':m.group(6)})
center=29823831; lo=center-2500; hi=center+180
print('ALLOC_PRD4')
for a in A:
 if lo<=a['c']<=hi and a['prd']==4: print(a)
print('WBCLR_PRD4_NEAREST_PRIOR_TID_ALLOC')
for w in W:
 if lo<=w['c']<=hi and w['prd']==4:
  prior=[a for a in A if a['tid']==w['tid'] and a['c']<=w['c']]
  print(w,'prior_alloc',prior[-1] if prior else None)
print('RD9_FU3_SCANLIKE')
for a in A:
 if lo<=a['c']<=hi and a['rd']==9 and a['fu']==3: print(a)
print('PRS1_4_USERS')
for a in A:
 if lo<=a['c']<=hi and a['prs1']==4: print(a)
print('KILLS_TID1_TID15_PHYS4_WRITERS')
ids={1,15}
for a in A:
 if lo<=a['c']<=hi and a['prd']==4: ids.add(a['tid'])
for k in K:
 if lo<=k['c']<=hi and k['tid'] in ids: print(k)
print('ALL_EVENTS_29823680_29823940')
ev=[]
for a in A:
 if 29823680<=a['c']<=29823940 and (a['prd']==4 or a['prs1']==4 or a['tid'] in (1,15,18,19) or (a['rd']==9 and a['fu']==3)):
  ev.append((a['c'],'A',a))
for w in W:
 if 29823680<=w['c']<=29823940 and (w['prd']==4 or w['tid'] in (1,15,18,19)):
  ev.append((w['c'],'W',w))
for k in K:
 if 29823680<=k['c']<=29823940 and k['tid'] in (1,15,18,19):
  ev.append((k['c'],'K',k))
for c,t,x in sorted(ev,key=lambda z:(z[0],z[1])): print(c,t,x)
'''
 p=r.run('python3 - <<\'PY2\'\n'+remote_py+'\nPY2',check=False,capture=True,timeout=100)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-500:])
finally:r.close()
