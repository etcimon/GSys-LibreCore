import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd="awk '/\[hang\]/{c++} c<=90' /opt/testharness/runs/hyp8-bootwitness-sfencefix-long1/output/run-hyp8.log 2>/dev/null | tail -90"
 p=r.run(cmd,check=False,capture=True,timeout=25)
 print(p.stdout[-10000:])
finally:r.close()
