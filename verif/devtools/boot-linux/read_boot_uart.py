import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 p=r.run('echo FAST; cat /opt/testharness/runs/hyp8-bootwitness-iqkill-fasttime/output/uart.txt 2>/dev/null; echo; echo CANON; cat /opt/testharness/runs/hyp8-bootwitness-iqkill-canonical400/output/uart.txt 2>/dev/null',check=False,capture=True,timeout=20)
 print(p.stdout)
finally:r.close()
