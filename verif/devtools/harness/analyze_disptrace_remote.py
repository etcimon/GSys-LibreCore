import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 remote_py=r'''import re,collections,os
path='/opt/testharness/runs/hyp8-bootwitness-squashfix3-disptrace/output/run-hyp8.log'
print('size',os.path.getsize(path) if os.path.exists(path) else -1)
alloc_re=re.compile(r'\[disp\] alloc c=(\d+) p=(\d+) tid=(\d+) bank=(\d+) ent=(\d+) fu=(\d+) rd=(\d+) prs1=(\d+) prs2=(\d+) prd=(\d+)')
kill_re=re.compile(r'\[disp\] kill c=(\d+) .*tid=(\d+) why=(\S+)')
allocs=[]; kills=[]
with open(path,errors='replace') as f:
 for line in f:
  m=alloc_re.search(line)
  if m:
   c,p,tid,bank,ent,fu,rd,prs1,prs2,prd=map(int,m.groups())
   allocs.append((c,p,tid,fu,rd,prs1,prs2,prd))
   continue
  m=kill_re.search(line)
  if m: kills.append(tuple(map(int,m.groups()[:2]))+(m.groups()[2],))
print('allocs',len(allocs),'kills',len(kills),'cyc',allocs[-1][0] if allocs else 0)
print('kill sample',kills[:12])
# Epilogue clusters: allocations writing ra/s0/s1/s2 close together.
targets={1,8,9,18}
clusters=[]
cur=[]
lastc=None
for a in allocs:
 c,p,tid,fu,rd,prs1,prs2,prd=a
 if rd in targets:
  if lastc is not None and c-lastc<=20: cur.append(a)
  else:
   if len(cur)>=2: clusters.append(cur)
   cur=[a]
  lastc=c
if len(cur)>=2: clusters.append(cur)
print('clusters',len(clusters))
shown=0
for cl in clusters:
 ds={a[4]:a for a in cl}
 if len(ds)>=3:
  prds={a[4]:a[7] for a in cl}
  dup=len(set(prds.values()))<len(prds)
  if dup or shown<20:
   print('cluster c',cl[0][0],'-',cl[-1][0],'seq',[(a[4],a[7],a[2],a[5],a[6]) for a in cl],'DUP' if dup else '')
   shown+=1
# Same phys allocated to different architectural rd in a short window.
print('close cross-rd same-prd pairs:')
count=0; suspicious_pairs=0
kill_by_tid={}
for kc,ktid,why in kills:
 kill_by_tid.setdefault(ktid,[]).append((kc,why))
for i,a in enumerate(allocs):
 for b in allocs[i+1:i+25]:
  if b[0]-a[0]>100: break
  if a[7]==b[7] and a[7]!=0 and a[4]!=b[4]:
   inter=[x for x in kill_by_tid.get(a[2],[]) if a[0] <= x[0] <= b[0]]
   cls='kill-between' if inter else 'NO-KILL-BETWEEN'
   if not inter: suspicious_pairs+=1
   if count<80 or not inter:
    print(' prd',a[7],'c',a[0],b[0],'rd',a[4],b[4],'tid',a[2],b[2],cls,inter[:2])
   count+=1
print('pairs',count,'suspicious_no_kill_between',suspicious_pairs)
# TID-generation analysis: a writeback clear after the same TID has been
# reallocated is a stale-completion or trans_id-misassociation candidate.
wb_re=re.compile(r'\[disp\] wbclr c=(\d+) port=(\d+) tid=(\d+) prd=(\d+) cmt=(\d+)')
wbs=[]
with open(path,errors='replace') as f:
 for line in f:
  m=wb_re.search(line)
  if m: wbs.append(tuple(map(int,m.groups())))
print('wbs',len(wbs))
alloc_events={}
for a in allocs:
 alloc_events.setdefault(a[2],[]).append(a)
susp=0
for c,port,tid,prd,cmt in wbs:
 evs=alloc_events.get(tid,[])
 earlier=[x for x in evs if x[0] < c]
 if len(earlier)>=2:
  print('WB_AFTER_REUSE c',c,'port',port,'tid',tid,'prd',prd,'cmt',cmt,
        'allocs',[(x[0],x[4],x[7]) for x in earlier[-4:]])
  susp+=1
  if susp>=60: break
print('wb_after_reuse_candidates',susp)
'''
 enc=base64.b64encode(remote_py.encode()).decode()
 p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=45)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-500:])
finally:r.close()
