import sys
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();p=r.run("grep -a 'hyp8-bootwitness-camref-openwrtinitrngj12-800' /opt/testharness/runs/bootwatch-active.log 2>/dev/null | tail -30",capture=True,check=False,timeout=10);print(p.stdout);r.close()
