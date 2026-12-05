import sys
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd="ls -l /opt/testharness/smt2pkg/Image-openwrt* 2>/dev/null; echo SHA; sha256sum /opt/testharness/smt2pkg/Image-openwrt* 2>/dev/null | head -30"
p=r.run(cmd,capture=True,check=False,timeout=20);print(p.stdout);r.close()
