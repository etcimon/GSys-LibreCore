import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 remote_py=r'''
import re,os
for tag in ['hyp8-bootwitness-squashfix3-disptrace','hyp8-bootwitness-squashfix3-flowtrace2']:
 path=f'/opt/testharness/runs/{tag}/output/run-hyp8.log'
 print('TAG',tag,'exists',os.path.exists(path),'size',os.path.getsize(path) if os.path.exists(path) else -1)
 if not os.path.exists(path): continue
 are=re.compile(r'\[disp\] alloc c=(\d+) p=(\d+) tid=(\d+) bank=(\d+) ent=(\d+) fu=(\d+) rd=(\d+) prs1=(\d+) prs2=(\d+) prd=(\d+)')
 rows=[]
 with open(path,errors='replace') as f:
  for line in f:
   m=are.search(line)
   if m:
    x=list(map(int,m.groups()))
    rows.append({'c':x[0],'p':x[1],'tid':x[2],'rd':x[6],'prs1':x[7],'prs2':x[8],'prd':x[9]})
 print('allocs',len(rows),'range',rows[0]['c'] if rows else 0,rows[-1]['c'] if rows else 0)
 hits=[]
 for a in rows:
  if a['rd']==1 and a['prd']:
   # a later s1 consumer using exactly this freshly written ra phys
   for b in rows:
    if b['c']<a['c']: continue
    if b['c']>a['c']+1200: break
    if b['rd']==9 and b['prs1']==a['prd']:
     hits.append((a,b)); break
 print('ra_dest_then_s1src_hits',len(hits))
 for a,b in hits[:40]: print('hit ra',a,'s1',b)
 # More general: same phys appears as prd of ra and prs1 of s1 anywhere within 300 cycles.
 hits2=[]
 for i,a in enumerate(rows):
  if a['rd']==1 and a['prd']:
   for b in rows[i+1:i+80]:
    if abs(b['c']-a['c'])>300: continue
    if b['rd']==9 and b['prs1']==a['prd']: hits2.append((a,b))
 print('hits2',len(hits2))
'''
 p=r.run('python3 - <<\'PY2\'\n'+remote_py+'\nPY2',check=False,capture=True,timeout=90)
 print(p.stdout[-10000:])
 if p.stderr: print('STDERR',p.stderr[-500:])
finally:r.close()
