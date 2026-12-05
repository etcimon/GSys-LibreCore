import sys
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
out=Path('/home/etcim/cva6-remote-runs/openwrt-norand')
out.mkdir(parents=True,exist_ok=True)
r.pull('/opt/testharness/smt2pkg/Image-openwrt-norand-product',out/'Image',optional=True)
r.pull('/opt/testharness/runs/fw1cpu-openwrt-norand/output/fw_payload.elf',out/'fw_payload.elf',optional=True)
print('done',out)
r.close()
