import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
import subprocess
for f in ['/opt/testharness/smt2pkg/lean/g6lc-hyp8-blsh1m.dtb','/opt/testharness/smt2pkg/lean/g6lc-hyp8-initzrb.dtb']:
 print('===',f)
 for args in [['fdtget','-t','s',f,'/chosen','bootargs'],['fdtget','-t','x',f,'/cpus','timebase-frequency']]:
  p=subprocess.run(args,capture_output=True,text=True)
  print(p.stdout.strip(),p.stderr.strip())
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
