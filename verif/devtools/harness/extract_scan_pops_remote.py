import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 remote_py=r'''
import re
for tag in ['hyp8-bootwitness-squashfix3-1cpu','hyp8-bootwitness-squashfix4-1cpu']:
 path=f'/opt/testharness/runs/{tag}/output/run-hyp8.log'
 print('TAG',tag)
 pops=[]
 for line in open(path,errors='replace'):
  m=re.search(r'\[smt-probe\] pop t=(\d+) port=(\d+) h=(\d+) pc=([0-9a-f]+)',line)
  if m: pops.append((int(m.group(1)),int(m.group(2)),int(m.group(4),16)))
 scan=0xffffffff80800142
 ss=[x for x in pops if x[2]==scan]
 print('scan pops',len(ss),'last20',ss[-20:])
 if ss:
  end=ss[-1][0]+200
  win=[x for x in pops if ss[-1][0]-500<=x[0]<=end]
  print('last scan window')
  for x in win[-180:]: print(x[0],x[1],hex(x[2]))
'''
 p=r.run('python3 - <<\'PY2\'\n'+remote_py+'\nPY2',check=False,capture=True,timeout=40)
 print(p.stdout[-12000:])
 if p.stderr: print('STDERR',p.stderr[-300:])
finally:r.close()
