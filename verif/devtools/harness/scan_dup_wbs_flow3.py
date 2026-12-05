import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 remote_py=r'''
import re,collections
path='/opt/testharness/runs/hyp8-bootwitness-squashfix3-flowtrace3/output/run-hyp8.log'
wb=re.compile(r'\[smt-flow\] wb cycle=(\d+) port=(\d+) id=(\d+) gen=(\d+) hart=(\d+) pc=([0-9a-f]+) issued=([01]) cancelled=([01]) data=([0-9a-f]+) ex=([01])')
W=[]
for line in open(path,errors='replace'):
 m=wb.search(line)
 if m:
  c,port,tid,gen,hart,pc,issued,canc,data,ex=m.groups()
  W.append({'c':int(c),'port':int(port),'id':int(tid),'gen':int(gen),'pc':pc,'issued':int(issued),'can':int(canc),'data':data,'ex':int(ex)})
print('total',len(W),'issued0',sum(x['issued']==0 for x in W))
# same id repeats within 4 cycles, same load port, first/second both non-cancel
out=[]
for i,a in enumerate(W):
 for b in W[i+1:i+8]:
  if b['c']>a['c']+4: break
  if b['id']==a['id'] and b['port']==a['port'] and b['c']>a['c'] and not a['can'] and not b['can']:
   out.append((a,b)); break
print('sameid_repeats4',len(out),'issued0second',sum(b['issued']==0 for a,b in out))
cnt=collections.Counter((a['pc'],b['c']-a['c']) for a,b in out)
print('top_pc_delta',cnt.most_common(15))
print('focused_near_fault')
for a,b in out:
 if 29823000<=a['c']<=29823950:
  print('A',a,'B',b)
print('last30')
for a,b in out[-30:]: print('A',a,'B',b)
'''
 p=r.run('python3 - <<\'PY2\'\n'+remote_py+'\nPY2',check=False,capture=True,timeout=130)
 print(p.stdout[-18000:])
 if p.stderr: print('STDERR',p.stderr[-500:])
finally:r.close()
