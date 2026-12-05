import sys
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 dst='/opt/testharness/runs/netboot41-f14probe-afterwatch.sh'
 r.push(Path('/mnt/e/cva6/.devin-tmp/netboot41-f14probe-afterwatch.sh'),dst)
 # The probe launcher change must be visible in the materialized netboot41 closure.
 src='/opt/testharness/runs/hyp8-net-netboot41-f14trace-pgo-build/output/source/verif/net/launch_netprobe.sh'
 r.run('mkdir -p /opt/testharness/runs/hyp8-net-netboot41-f14trace-pgo-build/output/source/verif/net',capture=True,check=False,timeout=10)
 r.push(Path('/mnt/e/cva6/verif/net/launch_netprobe.sh'),src)
 p=r.run(f'chmod +x {dst}; nohup bash {dst} >/opt/testharness/runs/netprobe8-f14trace.nohup 2>&1 </dev/null & echo watcher_pid=$!',capture=True,check=False,timeout=10)
 print(p.stdout)
finally:r.close()
