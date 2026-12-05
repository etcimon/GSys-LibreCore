import sys
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();p=r.run('tail -8 /tmp/autostop-diag.out 2>/dev/null; pgrep -af autostop-diag.py | grep -v pgrep || true',capture=True,check=False,timeout=10);print(p.stdout);r.close()
