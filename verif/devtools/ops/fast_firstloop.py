import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 cmd="echo FIRSTEC; grep -m1 'last_pc=ffffffff8080ec' /opt/testharness/runs/hyp8-bootwitness-iqkill-fasttime/output/run-hyp8.log; echo FIRSTEB; grep -m1 'last_pc=ffffffff8080eb' /opt/testharness/runs/hyp8-bootwitness-iqkill-fasttime/output/run-hyp8.log; echo FIRSTLOOPBACK; grep -m1 'last_pc=ffffffff8080ecb2' /opt/testharness/runs/hyp8-bootwitness-iqkill-fasttime/output/run-hyp8.log; echo BEFORE; grep -B2 -m1 'last_pc=ffffffff8080ec' /opt/testharness/runs/hyp8-bootwitness-iqkill-fasttime/output/run-hyp8.log | head -3"
 p=r.run(cmd,check=False,capture=True,timeout=20); print(p.stdout)
finally:r.close()
