import sys
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd="nproc; uptime; free -g | head -2";p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
