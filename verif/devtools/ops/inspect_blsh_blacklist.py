import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();p=r.run('grep -n bootargs /opt/testharness/smt2pkg/lean/g6lc-hyp8-blshzfast.dts',capture=True,check=False,timeout=10);print(p.stdout);r.close()
