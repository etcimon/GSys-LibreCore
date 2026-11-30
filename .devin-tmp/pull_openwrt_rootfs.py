import sys
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
out=Path('/home/etcim/cva6-remote-runs/openwrt-norand')
r.pull('/opt/testharness/cache/openwrt-norand/bin/targets/sifiveu/generic/openwrt-sifiveu-generic-rootfs.cpio.gz',out/'rootfs.cpio.gz',optional=True)
print('done')
r.close()
