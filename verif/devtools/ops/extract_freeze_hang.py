import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd="grep -a '\[hang\]' /opt/testharness/runs/hyp8-bootwitness-sfencefix-long1/output/run-hyp8.log 2>/dev/null | tail -30; echo COUNT; grep -a '\[hang\]' /opt/testharness/runs/hyp8-bootwitness-sfencefix-long1/output/run-hyp8.log 2>/dev/null | wc -l"
 p=r.run(cmd,check=False,capture=True,timeout=25)
 print(p.stdout[-7000:])
finally:r.close()
