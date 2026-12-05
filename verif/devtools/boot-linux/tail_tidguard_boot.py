import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd="echo TAIL; tail -100 /opt/testharness/runs/hyp8-bootwitness-tidguard-1cpu/output/run-hyp8.log 2>/dev/null; echo FILES; ls -lh /opt/testharness/runs/hyp8-bootwitness-tidguard-1cpu/output 2>/dev/null"
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout[-10000:])
finally:r.close()
