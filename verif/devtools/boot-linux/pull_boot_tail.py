import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 for tag in ['hyp8-bootwitness-lbypkill-1cpu','hyp8-bootwitness-lbypkill-long1']:
  p=r.run(f"echo ==={tag}; tail -180 /opt/testharness/runs/{tag}/output/run-hyp8.log 2>/dev/null",check=False,capture=True,timeout=25)
  print(p.stdout[-18000:])
finally:r.close()
