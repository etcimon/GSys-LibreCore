import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd='grep -aE "calling  |initcall .* returned" /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxsstc12-800/output/uart.txt 2>/dev/null | tail -10';p=r.run(cmd,capture=True,check=False,timeout=10);print(p.stdout);r.close()
