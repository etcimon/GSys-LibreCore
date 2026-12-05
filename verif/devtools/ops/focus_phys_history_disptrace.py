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
ki=re.compile(r'\[disp\] kill c=(\d+)(?: port=(\d+)| bank=(\d+) ent=(\d+))? tid=(\d+) why=([^ ]+)')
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
print('counts',len(A),len(W),len(K))
center=29823844; lo=center-1800; hi=center+120
bytid={}
for a in A: bytid.setdefault(a['tid'],[]).append(a)
print('rd9fu3_scanlike')
for a in A:
 if lo<=a['c']<=hi and a['rd']==9 and a['fu']==3: print(a)
print('allocations_prd4')
for a in A:
 if lo<=a['c']<=hi and a['prd']==4: print(a)
print('wbclr_prd4_joined')
for w in W:
 if lo-500<=w['c']<=hi and w['prd']==4:
  print(w,'alloc',bytid.get(w['tid']))
print('s1_users_prs1_4')
for a in A:
 if lo<=a['c']<=hi and a['prs1']==4: print(a)
print('kills_relevant')
ids=set()
for a in A:
 if lo<=a['c']<=hi and (a['prd']==4 or a['prs1']==4 or (a['rd']==9 and a['fu']==3)): ids.add(a['tid'])
for k in K:
 if lo-200<=k['c']<=hi and k['tid'] in ids: print(k)
'''
 p=r.run('python3 - <<\'PY2\'\n'+remote_py+'\nPY2',check=False,capture=True,timeout=100)
 print(p.stdout[-14000:])
 if p.stderr: print('STDERR',p.stderr[-500:])
finally:r.close()
