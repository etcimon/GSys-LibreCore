import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
p=r.run('tail -120 /opt/testharness/runs/hyp8-bootwitness-iqkill-1cpu/output/uart.txt; echo LONG; tail -80 /opt/testharness/runs/hyp8-bootwitness-iqkill-long1/output/uart.txt',capture=True,check=False,timeout=25)
print(p.stdout)
r.close()
