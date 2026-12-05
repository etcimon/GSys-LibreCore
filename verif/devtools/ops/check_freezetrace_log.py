import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 path='/opt/testharness/runs/hyp8-bootwitness-sfencefix-freezetrace/output/run-hyp8.log'
 cmd=f"ls -lh {path}; echo TAIL; tail -60 {path} 2>/dev/null | tr '\r' '\n' | tail -45"
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout[-10000:])
 if p.stderr: print('ERR',p.stderr[-1000:])
finally:r.close()
