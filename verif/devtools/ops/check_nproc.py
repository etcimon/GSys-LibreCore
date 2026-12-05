import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();p=r.run('nproc;lscpu | head -15',capture=True,check=False,timeout=10);print(p.stdout);r.close()
