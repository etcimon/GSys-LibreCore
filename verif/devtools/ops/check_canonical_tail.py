import sys
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();p=r.run('tail -12 /opt/testharness/runs/hyp8-bootwitness-camref-canonical2500r/output/uart.txt;grep -a cycprog /opt/testharness/runs/hyp8-bootwitness-camref-canonical2500r/output/run-hyp8.log|tail -1',capture=True,check=False,timeout=10);print(p.stdout);r.close()
