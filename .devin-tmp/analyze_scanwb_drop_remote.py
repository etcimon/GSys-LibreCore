import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
remote_py=r'''
import re,collections
path='/opt/testharness/runs/hyp8-bootwitness-squashfix3-flowtrace2/output/run-hyp8.log'
wb_re=re.compile(r'\[smt-flow\] wb cycle=(\d+) port=(\d+) id=(\d+) gen=(\d+) hart=(\d+) pc=([0-9a-f]+) issued=([01]) cancelled=([01]) data=([0-9a-f]+) ex=([01])')
ret_re=re.compile(r'\[smt-flow\] retire cycle=(\d+) port=(\d+) id=(\d+) gen=(\d+) hart=(\d+) pc=([0-9a-f]+) rd=(\d+) result=([0-9a-f]+) valid=([01]) issued=([01]) drop=([01]) ex=([01]) replay=([01])')
SCAN=0xffffffff80800142
wbs={}; rets={}
with open(path,errors='replace') as f:
 for line in f:
  m=wb_re.search(line)
  if m and int(m.group(6),16)==SCAN:
   x=list(m.groups()); wbs[(int(x[2]),int(x[3]))]={'c':int(x[0]),'data':int(x[8],16),'can':int(x[7]),'ex':int(x[9]),'prd':-1,'prs1p':-1}
  m=ret_re.search(line)
  if m and int(m.group(6),16)==SCAN:
   x=list(m.groups()); rets[(int(x[2]),int(x[3]))]={'c':int(x[0]),'drop':int(x[10]),'ex':int(x[11]),'rep':int(x[12]),'res':int(x[7],16)}
print('scanwbs',len(wbs),'scanrets',len(rets))
rows=[]
for k,w in wbs.items():
 q=rets.get(k)
 rows.append((w['c'],k,w,q))
print('wb_with_retire_drop1',sum(1 for _,_,_,q in rows if q and q['drop']))
print('wb_without_retire_record',sum(1 for _,_,_,q in rows if not q))
print('sample_drop_wb')
for c,k,w,q in rows:
 if q and q['drop']:
  print(c,'idg',k,'data',hex(w['data']),'prd',w['prd'],'src',w['prs1p'],'retc',q['c'],'res',hex(q['res']))
print('sample_missing_retire')
n=0
for c,k,w,q in rows:
 if not q and n<20:
  print(c,'idg',k,'data',hex(w['data']),'prd',w['prd'],'src',w['prs1p'])
  n+=1
# all writeback data distribution; code-like or misaligned suspicious
susp=[x for x in rows if (x[2]['data']&7) or (0xffffffff80800000<=x[2]['data']<=0xffffffff80810000)]
print('suspicious_wb_data',len(susp))
for c,k,w,q in susp[:30]: print('susp',c,k,hex(w['data']),'drop',q and q['drop'])
'''
try:
 p=r.run('python3 - <<\'PY2\'\n'+remote_py+'\nPY2',check=False,capture=True,timeout=80)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-500:])
finally:r.close()
