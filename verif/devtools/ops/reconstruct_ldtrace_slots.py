import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 remote_py=r'''
import re,collections,os
path='/opt/testharness/runs/hyp8-bootwitness-squashfix3-ldtrace/output/run-hyp8.log'
req=re.compile(r'\[ld-trace\] c=(\d+) h=0 LU-REQ id=(\d+) idx=([0-9a-f]+) tid=(\d+) st=([0-9a-f]+) ldbuf_v=([01]+)')
rsp=re.compile(r'\[ld-trace\] c=(\d+) h=0 LU-RSP rid=(\d+) rdata=([0-9a-f]+) ldbuf_v=([01]+) ldbuf_tid=(\d+)')
wb=re.compile(r'\[ld-trace\] c=(\d+) h=0 LU-WB tid=(\d+) ex=(\d+)')
# slots indexed by bit number; print vector is MSB-first, so convert bitstring position.
def bits(s): return {i for i in range(len(s)) if s[len(s)-1-i]=='1'}
slots={}; rspd=set(); alloc_hist=collections.defaultdict(list); collisions=[]; wbs=[]; events=[]
lastv=set()
for line in open(path,errors='replace'):
 m=req.search(line)
 if m:
  c,rid,idx,tid,st,lv=m.groups(); c=int(c); rid=int(rid); tid=int(tid)
  same=[(s,x['tid'],x['c'],s in rspd) for s,x in slots.items() if x['tid']==tid]
  if same:
   collisions.append(('alloc-reuse',c,rid,tid,same,lv))
  slots[rid]={'tid':tid,'c':c,'idx':idx}; alloc_hist[tid].append((c,rid)); rspd.discard(rid)
  events.append((c,'REQ',rid,tid,lv)); continue
 m=rsp.search(line)
 if m:
  c,rid,data,lv,ltid=m.groups(); c=int(c); rid=int(rid); ltid=int(ltid)
  rspd.add(rid); events.append((c,'RSP',rid,ltid,data,lv)); continue
 m=wb.search(line)
 if m:
  c,tid,ex=m.groups(); c=int(c); tid=int(tid)
  same=[(s,x['tid'],x['c'],s in rspd) for s,x in list(slots.items()) if x['tid']==tid]
  wbs.append((c,tid,ex,same))
  events.append((c,'WB',tid,ex,same))
  # heuristic: pop one matching slot, prefer responded oldest
  if same:
   same_sorted=sorted(same,key=lambda z:(not z[3],z[2]))
   slots.pop(same_sorted[0][0],None); rspd.discard(same_sorted[0][0])
  continue
# duplicate writebacks close together, with slot ownership state
dups=[]
bytid=collections.defaultdict(list)
for x in wbs: bytid[x[1]].append(x)
for tid,arr in bytid.items():
 for i in range(1,len(arr)):
  if arr[i][0]-arr[i-1][0]<=4:
   dups.append((tid,arr[i-1],arr[i]))
print('size',os.path.getsize(path),'wbs',len(wbs),'alloc_reuse_collisions',len(collisions),'close_dups',len(dups))
print('alloc_reuse_head')
for x in collisions[:20]: print(x)
print('alloc_reuse_tail')
for x in collisions[-40:]: print(x)
print('dup_detail_tail')
for x in dups[-60:]: print(x)
print('dup_same_multi_slots')
ms=[]
for tid,a,b in dups:
 if len(a[3])>1 or len(b[3])>1: ms.append((tid,a,b))
print('count',len(ms))
for x in ms[-40:]: print(x)
'''
 p=r.run('python3 - <<\'PY2\'\n'+remote_py+'\nPY2',check=False,capture=True,timeout=150)
 print(p.stdout[-24000:])
 if p.stderr: print('STDERR',p.stderr[-500:])
finally:r.close()
