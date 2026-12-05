import sys
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 r.push(Path('/mnt/e/cva6/.devin-tmp/netboot43-legacyfix-postfinal.sh'),'/opt/testharness/runs/netboot43-legacyfix-postfinal.sh')
 p=r.run('tr -d "\r" </opt/testharness/runs/netboot43-legacyfix-postfinal.sh >/opt/testharness/runs/netboot43-legacyfix-postfinal.lf.sh; chmod +x /opt/testharness/runs/netboot43-legacyfix-postfinal.lf.sh; nohup bash /opt/testharness/runs/netboot43-legacyfix-postfinal.lf.sh >/opt/testharness/runs/netboot43-legacyfix-watch.out 2>&1 </dev/null & echo watcher_pid=$!',capture=True,check=False,timeout=10)
 print(p.stdout,p.stderr)
finally:r.close()
