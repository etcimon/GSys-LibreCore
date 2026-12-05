import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
from pathlib import Path
r=th.Remote(th.HOST);r.start_master()
r.push(Path('.devin-tmp/netboot4-postbuild.sh'),'/tmp/netboot4-postbuild.sh')
# Ensure the final loopback test is present in the uploaded closure copy when it appears.
r.push(Path('verif/tests/custom/hyp8_net_virtio_loopback_asm.S'),'/tmp/hyp8_net_virtio_loopback_asm.S.final')
p=r.run('chmod +x /tmp/netboot4-postbuild.sh; nohup /tmp/netboot4-postbuild.sh >/tmp/netboot4-postbuild.nohup 2>&1 & echo POSTBUILD_PID=$!',capture=True,check=False,timeout=15)
print(p.stdout);r.close()
