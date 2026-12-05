import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
remote=r'''
import os,re
for tag in ["hyp8-bootwitness-sfencefix-1cpu","hyp8-bootwitness-tidguard-1cpu","hyp8-bootwitness-lbypkill-1cpu","hyp8-bootwitness-iqkill-1cpu"]:
 p=f"/opt/testharness/runs/{tag}/output/run-hyp8.log"
 if not os.path.exists(p): print(tag,"missing"); continue
 n=0; first=[]; last=[]
 for line in open(p,errors="replace"):
  if "[ptw-err]" in line:
   n+=1
   if len(first)<2:first.append(line.strip()[:220])
   last=(last+[line.strip()[:220]])[-2:]
 print(tag,"ptw",n,"first",first,"last",last)
'''
try:
 enc=base64.b64encode(remote.encode()).decode()
 p=r.run('echo '+enc+' | base64 -d | python3',capture=True,check=False,timeout=60)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-500:])
finally:r.close()
