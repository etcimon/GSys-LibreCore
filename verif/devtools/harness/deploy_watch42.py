import sys
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 dst='/opt/testharness/runs/netboot42-legacy-postfinal.sh'
 r.push(Path('/mnt/e/cva6/.devin-tmp/netboot42-legacy-postfinal.sh'),dst)
 p=r.run(f'chmod +x {dst}; nohup bash {dst} >/opt/testharness/runs/netboot42-legacy-postfinal.nohup 2>&1 </dev/null & echo watcher_pid=$!',capture=True,check=False,timeout=10)
 print(p.stdout)
finally:r.close()
