import sys
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 r.push(Path('/mnt/e/cva6/.devin-tmp/netboot44-rxdrain-postfinal.sh'),'/opt/testharness/runs/netboot44-rxdrain-postfinal.sh')
 p=r.run('tr -d "\r" </opt/testharness/runs/netboot44-rxdrain-postfinal.sh >/opt/testharness/runs/netboot44-rxdrain-postfinal.lf.sh; chmod +x /opt/testharness/runs/netboot44-rxdrain-postfinal.lf.sh; if test -f /opt/testharness/runs/netboot44-rxdrain-watch.pid && kill -0 $(cat /opt/testharness/runs/netboot44-rxdrain-watch.pid) 2>/dev/null; then echo watcher_already_running; else nohup bash /opt/testharness/runs/netboot44-rxdrain-postfinal.lf.sh >/opt/testharness/runs/netboot44-rxdrain-watch.out 2>&1 </dev/null & echo $! >/opt/testharness/runs/netboot44-rxdrain-watch.pid; echo watcher_pid=$(cat /opt/testharness/runs/netboot44-rxdrain-watch.pid); fi',capture=True,check=False,timeout=10)
 print(p.stdout,p.stderr)
finally:r.close()
