import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''import re
p="/opt/testharness/runs/hyp8-bootwitness-iqkill-canonical400/output/run-hyp8.log"
for x in open(p,errors="replace"):
 m=re.search(r"cyc=(\d+).*last_pc=([0-9a-f]+)",x)
 if m and int(m.group(2),16)>=0xffffffff80000000:
  print(m.group(1),m.group(2));break
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+' | base64 -d | python3',capture=True,check=False,timeout=15);print(p.stdout);r.close()
