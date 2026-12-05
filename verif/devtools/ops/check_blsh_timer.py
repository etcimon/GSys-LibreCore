import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();p=r.run('grep "Platform Timer" /opt/testharness/runs/hyp8-bootwitness-camref-openwrtblsh300/output/uart.txt /opt/testharness/runs/hyp8-bootwitness-camref-openwrtminscan600/output/uart.txt 2>/dev/null',capture=True,check=False,timeout=10);print(p.stdout);r.close()
