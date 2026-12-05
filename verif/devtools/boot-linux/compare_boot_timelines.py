import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote = r'''
import re
for d in ['hyp8-bootwitness-iqkill-fasttime','hyp8-bootwitness-iqkill-fastsmall','hyp8-bootwitness-iqkill-norand64']:
 p='/opt/testharness/runs/'+d+'/output/run-hyp8.log'
 try:t=open(p,errors='replace').read()
 except:continue
 print('===',d)
 rows=[]
 for m in re.finditer(r'cyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)',t):
  rows.append((int(m.group(1)),int(m.group(2)),m.group(3)))
 for mark in range(5000000,40000000,5000000):
  near=min(rows,key=lambda x:abs(x[0]-mark),default=None)
  if near: print(mark,near)
 print('last',rows[-1] if rows else None)
'''
r=th.Remote(th.HOST);r.start_master()
p=r.run('python3 - <<\'RP\'\n'+remote+'\nRP',check=False,capture=True,timeout=20)
print(p.stdout); print(p.stderr[-300:])
r.close()
