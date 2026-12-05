import sys
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();p=r.run('tail -14 /opt/testharness/runs/hyp8-bootwitness-camref-openwrtblshj12-500/output/uart.txt 2>/dev/null',capture=True,check=False,timeout=10);print(p.stdout);r.close()
