import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
from pathlib import Path
r=th.Remote(th.HOST);r.start_master()
dst='/opt/testharness/runs/hyp8-net-netboot3-pgo-build/data/hyp8-net-closure-netboot3/verif/tests/custom/hyp8_net_virtio_loopback_asm.S'
r.push(Path('verif/tests/custom/hyp8_net_virtio_loopback_asm.S'),dst)
p=r.run('sha256sum '+dst,capture=True,check=False,timeout=15);print(p.stdout);r.close()
