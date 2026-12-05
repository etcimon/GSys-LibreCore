import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd='find /opt/testharness/cache /opt/testharness/runs -name "Image-openwrt-norand-product" -o -name "vmlinux" 2>/dev/null | head -30';p=r.run(cmd,capture=True,check=False,timeout=20);print(p.stdout);r.close()
