import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
p=r.run('command -v dtc || echo NO_DTC; command -v fdtget || echo NO_FDTGET',capture=True,check=False,timeout=10)
print(p.stdout);r.close()
