import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 p=r.run("tail -8 /opt/testharness/runs/hyp8-bootwitness-iqkill-canonical400/output/run-hyp8.log; echo UART; tail -c 600 /opt/testharness/runs/hyp8-bootwitness-iqkill-canonical400/output/uart.txt",check=False,capture=True,timeout=20)
 print(p.stdout)
finally:r.close()
