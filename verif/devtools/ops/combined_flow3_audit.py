import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 remote_py=r'''
import re,collections,bisect
path='/opt/testharness/runs/hyp8-bootwitness-squashfix3-flowtrace3/output/run-hyp8.log'
al=re.compile(r'\[smt-flow\] alloc cycle=(\d+) port=(\d+) id=(\d+) gen=(\d+) hart=(\d+) pc=([0-9a-f]+) insn=([0-9a-f]+) fu=(\d+) op=(\d+) rd=(\d+) rs1=(\d+) rs2=(\d+)')
op=re.compile(r'\[smt-flow\] operands time=(\d+) port=(\d+) id=(\d+) hart=(\d+) pc=([0-9a-f]+) fu=(\d+) a=([0-9a-f]+) b=([0-9a-f]+) imm=([0-9a-f]+)')
rt=re.compile(r'\[smt-flow\] retire cycle=(\d+) port=(\d+) id=(\d+) gen=(\d+) hart=(\d+) pc=([0-9a-f]+) rd=(\d+) result=([0-9a-f]+) valid=([01]) issued=([01]) drop=([01]) ex=([01]) replay=([01])')
wb=re.compile(r'\[smt-flow\] wb cycle=(\d+) port=(\d+) id=(\d+) gen=(\d+) hart=(\d+) pc=([0-9a-f]+) issued=([01]) cancelled=([01]) data=([0-9a-f]+) ex=([01])')
A=collections.defaultdict(list); O=[]; Rfocus=[]; Wfocus=[]; MV=[]; replaypc=collections.Counter()
for line in open(path,errors='replace'):
 if 'mem_violation' in line or 'lu_replay' in line: MV.append(line.rstrip())
 m=al.search(line)
 if m:
  c,p,tid,g,h,pc,ins,fu,opx,rd,rs1,rs2=m.groups()
  aa={'c':int(c),'id':int(tid),'gen':int(g),'pc':pc,'insn':ins,'fu':int(fu),'op':int(opx),'rd':int(rd),'rs1':int(rs1)}
  A[(int(tid),pc)].append(aa)
 m=op.search(line)
 if m:
  t,p,tid,h,pc,fu,a,b,imm=m.groups()
  if int(fu)==1: O.append({'t':int(t),'id':int(tid),'pc':pc,'fu':int(fu),'a':int(a,16),'b':int(b,16),'imm':int(imm,16)})
 m=rt.search(line)
 if m:
  c,p,tid,g,h,pc,rd,res,val,iss,drop,ex,rep=m.groups()
  rr={'c':int(c),'id':int(tid),'gen':int(g),'pc':pc,'rd':int(rd),'res':res,'valid':int(val),'issued':int(iss),'drop':int(drop),'ex':int(ex),'replay':int(rep)}
  if int(rep): replaypc[pc]+=1
  if int(tid) in (8,20) or int(rep): Rfocus.append(rr)
 m=wb.search(line)
 if m:
  c,p,tid,g,h,pc,iss,canc,data,ex=m.groups()
  if int(tid) in (8,20): Wfocus.append({'c':int(c),'port':int(p),'id':int(tid),'gen':int(g),'pc':pc,'issued':int(iss),'can':int(canc),'data':data,'ex':int(ex)})
print('memviol_lines',len(MV))
for x in MV[-20:]: print('MV',x[:500])
print('replay_retire_count',sum(x['replay'] for x in Rfocus),'topreplays',replaypc.most_common(12))
print('focus_retire_tail')
for x in Rfocus[-80:]: print('R',x)
print('focus_wb_tail')
for x in Wfocus[-70:]: print('W',x)
# zicclsm scan
sizes={37:8,39:4,40:4,42:2,43:2,45:1,47:1}
names={37:'LD',39:'LW',40:'LWU',42:'LH',43:'LHU',45:'LB',47:'LBU'}
counts=collections.Counter(); wrap=[]; rows=0; missing=0
for o in O:
 arr=A.get((o['id'],o['pc']),[])
 if not arr: missing+=1; continue
 ix=bisect.bisect_right([x['c'] for x in arr],o['t']+20)-1
 if ix<0: missing+=1; continue
 aa=arr[ix]; sz=sizes.get(aa['op'])
 if not sz: continue
 rows+=1; ea=(o['a']+o['imm'])&((1<<64)-1); off=ea&7
 w=(off!=0) if sz==8 else ((off>4) if sz==4 else ((off==7) if sz==2 else False))
 counts[(names[aa['op']],off,w)]+=1
 if w: wrap.append((o['t'],o['id'],aa['gen'],aa['pc'],names[aa['op']],hex(ea),off,hex(o['a']),hex(o['imm'])))
print('zic_rows',rows,'missing',missing,'wrap_count',len(wrap),'counts',counts.most_common(25))
print('wrap_tail')
for x in wrap[-100:]: print('Z',x)
'''
 p=r.run('python3 - <<\'PY2\'\n'+remote_py+'\nPY2',check=False,capture=True,timeout=240)
 print(p.stdout[-30000:])
 if p.stderr: print('STDERR',p.stderr[-500:])
finally:r.close()
