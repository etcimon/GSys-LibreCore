import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 remote_py=r'''
import re,collections
path='/opt/testharness/runs/hyp8-bootwitness-squashfix3-flowtrace3/output/run-hyp8.log'
al=re.compile(r'\[smt-flow\] alloc cycle=(\d+) port=(\d+) id=(\d+) gen=(\d+) hart=(\d+) pc=([0-9a-f]+) insn=([0-9a-f]+) fu=(\d+) op=(\d+) rd=(\d+) rs1=(\d+) rs2=(\d+)')
op=re.compile(r'\[smt-flow\] operands time=(\d+) port=(\d+) id=(\d+) hart=(\d+) pc=([0-9a-f]+) fu=(\d+) a=([0-9a-f]+) b=([0-9a-f]+) imm=([0-9a-f]+)')
A={}; O=[]
for line in open(path,errors='replace'):
 m=al.search(line)
 if m:
  c,p,tid,g,h,pc,ins,fu,opx,rd,rs1,rs2=m.groups(); A[(int(tid),int(g))]={'c':int(c),'pc':pc,'insn':ins,'fu':int(fu),'op':int(opx),'rd':int(rd),'rs1':int(rs1)}
 m=op.search(line)
 if m:
  t,p,tid,h,pc,fu,a,b,imm=m.groups(); O.append({'t':int(t),'id':int(tid),'pc':pc,'fu':int(fu),'a':int(a,16),'b':int(b,16),'imm':int(imm,16)})
# op numeric values in g6lc_core_pkg order
sizes={37:8,39:4,40:4,42:2,43:2,45:1,47:1}
names={37:'LD',39:'LW',40:'LWU',42:'LH',43:'LHU',45:'LB',47:'LBU'}
rows=[]; counts=collections.Counter(); wrap=[]
for o in O:
 if o['fu']!=1: continue
 # choose newest alloc for same tid at/before operand time; generation unknown, use pc matching if possible
 cand=[]
 for (tid,g),a in A.items():
  if tid==o['id'] and a['pc']==o['pc'] and a['c']<=o['t']+20: cand.append(a)
 aa=cand[-1] if cand else None
 if not aa: continue
 opx=aa['op']; sz=sizes.get(opx)
 if not sz: continue
 ea=(o['a']+o['imm'])&((1<<64)-1); off=ea&7
 if sz==8: w=off!=0
 elif sz==4: w=off>4
 elif sz==2: w=off==7
 else: w=False
 key=(names[opx],off,w)
 counts[key]+=1
 rows.append((o['t'],o['id'],aa['pc'],names[opx],hex(ea),off,w,hex(o['a']),hex(o['imm'])))
 if w: wrap.append(rows[-1])
print('load_rows',len(rows),'wrap_rows',len(wrap))
print('counts',counts.most_common(30))
print('last_wraps')
for x in wrap[-80:]: print(x)
print('near_fault_wraps')
for x in wrap:
 if x[0]>29800000: print(x)
'''
 p=r.run('python3 - <<\'PY2\'\n'+remote_py+'\nPY2',check=False,capture=True,timeout=130)
 print(p.stdout[-18000:])
 if p.stderr: print('STDERR',p.stderr[-400:])
finally:r.close()
