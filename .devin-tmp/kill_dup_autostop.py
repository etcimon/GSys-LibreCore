import sys
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();p=r.run('kill 838855 2>/dev/null || true; pgrep -af autostop-diag.py || true',capture=True,check=False,timeout=10);print(p.stdout);r.close()
