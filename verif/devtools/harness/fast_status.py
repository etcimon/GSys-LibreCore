import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 cmd="echo TAIL; tail -30 /opt/testharness/runs/hyp8-bootwitness-iqkill-fasttime/output/run-hyp8.log; echo UARTTAIL; tail -c 500 /opt/testharness/runs/hyp8-bootwitness-iqkill-fasttime/output/uart.txt; echo; echo ERR; grep -E '%Error|Assertion|Oops|panic' /opt/testharness/runs/hyp8-bootwitness-iqkill-fasttime/output/run-hyp8.log | tail -5"
 p=r.run(cmd,check=False,capture=True,timeout=20); print(p.stdout)
finally:r.close()
