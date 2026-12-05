import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 remote_py=r'''
import re,collections,os
path='/opt/testharness/runs/hyp8-bootwitness-squashfix3-ldtrace/output/run-hyp8.log'
req=re.compile(r'\[ld-trace\] c=(\d+) h=(\d+) LU-REQ id=(\d+) idx=([0-9a-f]+) tid=(\d+) st=([0-9a-f]+) ldbuf_v=([01]+)')
rsp=re.compile(r'\[ld-trace\] c=(\d+) h=(\d+) LU-RSP rid=(\d+) rdata=([0-9a-f]+) ldbuf_v=([01]+) ldbuf_tid=(\d+)')
wb=re.compile(r'\[ld-trace\] c=(\d+) h=(\d+) LU-WB tid=(\d+) ex=(\d+)')
tag=re.compile(r'\[ld-trace\] c=(\d+) h=(\d+) LU-TAG tag=([0-9a-f]+) kill=(\d+) last_id=(\d+)')
outstand={}; events=[]; mism=[]; multi=collections.defaultdict(list); wbhist=collections.defaultdict(list); reqs=[]
for line in open(path,errors='replace'):
 m=req.search(line)
 if m:
  c,h,rid,idx,tid,st,lv=m.groups(); c=int(c); rid=int(rid); tid=int(tid)
  # replace outstanding generation for this rid
  outstand[rid]=(tid,c,idx)
  reqs.append((c,rid,tid,idx)); events.append((c,'REQ',rid,tid,idx))
 m=rsp.search(line)
 if m:
  c,h,rid,data,lv,ltid=m.groups(); c=int(c); rid=int(rid); ltid=int(ltid)
  multi[(rid,tuple(outstand.get(rid,(-1,0,''))[:2]))].append(c)
  ot=outstand.get(rid)
  ok=(ot and ot[0]==ltid)
  if not ok: mism.append((c,rid,ltid,data,ot,lv))
  events.append((c,'RSP',rid,ltid,data,ot))
 m=wb.search(line)
 if m:
  c,h,tid,ex=m.groups(); c=int(c); tid=int(tid)
  wbhist[tid].append(c); events.append((c,'WB',tid,ex))
print('size',os.path.getsize(path),'reqs',len(reqs),'rsps',sum(len(v) for v in multi.values()),'mismatches',len(mism),'events',len(events))
print('mismatch_head')
for x in mism[:30]: print(x)
print('mismatch_tail')
for x in mism[-30:]: print(x)
print('multi_response_generations')
mm=[]
for k,v in multi.items():
 if len(v)>1: mm.append((k,v))
print(len(mm))
for x in mm[-30:]: print(x)
print('duplicate_wb_same_tid_close_tail')
dups=[]
for tid,cs in wbhist.items():
 for i in range(1,len(cs)):
  if cs[i]-cs[i-1]<=4: dups.append((tid,cs[i-1],cs[i]))
print('count',len(dups),'tail',dups[-30:])
print('tail_events')
for x in events[-80:]: print(x)
'''
 p=r.run('python3 - <<\'PY2\'\n'+remote_py+'\nPY2',check=False,capture=True,timeout=100)
 print(p.stdout[-20000:])
 if p.stderr: print('STDERR',p.stderr[-500:])
finally:r.close()
