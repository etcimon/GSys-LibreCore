import sys,re
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 remote_py=r'''import re
p='/opt/testharness/runs/hyp8-bootwitness-miswrap-1cpu/output/run-hyp8.log'
last=0; chars=''; found=None
for line in open(p,errors='replace'):
 m=re.search(r'cyc=(\d+)',line)
 if m: last=int(m.group(1))
 m=re.search(r'\[uart\] (.)',line)
 if m:
  chars=(chars+m.group(1))[-80:]
  if 'Unable to handle' in chars and found is None:
   found=(last,chars); break
print('found',found)
'''
 import base64
 enc=base64.b64encode(remote_py.encode()).decode()
 p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=25)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-300:])
finally:r.close()
