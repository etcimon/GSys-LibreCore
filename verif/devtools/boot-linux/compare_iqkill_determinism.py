import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
remote=r'''
import re
for tag in ['hyp8-bootwitness-iqkill-1cpu','hyp8-bootwitness-iqkill-long1']:
 p=f'/opt/testharness/runs/{tag}/output/run-hyp8.log'
 vals={}
 for x in open(p,errors='replace'):
  m=re.search(r'\[cycprog\].*cyc=(\d+).*retired=(\d+).*last_pc=([0-9a-f]+)',x)
  if m: vals[int(m.group(1))]=(int(m.group(2)),m.group(3))
 print(tag,[(c,vals.get(c)) for c in [45000000,47500000,48000000,50000000,55000000]])
'''
enc=base64.b64encode(remote.encode()).decode(); p=r.run('echo '+enc+' | base64 -d | python3',capture=True,check=False,timeout=30)
print(p.stdout)
r.close()
