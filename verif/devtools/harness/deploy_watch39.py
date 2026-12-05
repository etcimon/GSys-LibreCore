import sys
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 dst='/opt/testharness/runs/netboot39-rvficpl-postfinal.sh'
 r.push(Path('/mnt/e/cva6/.devin-tmp/netboot39-rvficpl-postfinal.sh'),dst)
 r.run('chmod +x '+dst+'; nohup '+dst+' </dev/null >/opt/testharness/runs/netboot39-watch.out 2>&1 & echo watchpid=$!',capture=True,check=False,timeout=10)
 print('watcher deployed')
finally:r.close()
