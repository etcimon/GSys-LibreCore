import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
from pathlib import Path
r=th.Remote(th.HOST); r.start_master()
try:
    r.push(Path('E:/cva6/.devin-tmp/build_launch_netprobe2_remote.sh'),'/opt/testharness/runs/build_launch_netprobe2_remote.sh')
    p=r.run('chmod +x /opt/testharness/runs/build_launch_netprobe2_remote.sh; nohup /opt/testharness/runs/build_launch_netprobe2_remote.sh >/opt/testharness/runs/netprobe2-launch.log 2>&1 & echo netprobe2_launcher_pid=$!',capture=True,check=False,timeout=10)
    print(p.stdout); print(p.stderr)
finally:
    r.close()
