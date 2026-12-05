import sys
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();p=r.run('cat /tmp/autostop-diag.py 2>/dev/null',capture=True,check=False,timeout=15);print(p.stdout);r.close()
