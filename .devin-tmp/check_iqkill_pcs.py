import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
remote=r'''
import re
p="/opt/testharness/runs/hyp8-bootwitness-iqkill-1cpu/output/run-hyp8.log"
ms=[]
for x in open(p,errors="replace"):
 m=re.search(r"\[cycprog\].*cyc=(\d+).*retired=(\d+).*last_pc=([0-9a-f]+)",x)
 if m: ms.append((int(m.group(1)),int(m.group(2)),m.group(3)))
print("last80")
for x in ms[-80:]: print(x)
'''
try:
 enc=base64.b64encode(remote.encode()).decode()
 p=r.run('echo '+enc+' | base64 -d | python3',capture=True,check=False,timeout=60)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-500:])
finally:r.close()
