import sys
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 # Stop the obsolete/mispathed netboot43 watcher and the just-started mispathed netboot44 watcher.
 r.run('kill 3641364 3664282 2>/dev/null || true',capture=True,check=False,timeout=10)
 r.push(Path('/mnt/e/cva6/.devin-tmp/netboot44-rxdrain-postfinal.sh'),'/opt/testharness/runs/netboot44-rxdrain-postfinal.sh')
 cmd='tr -d "\r" </opt/testharness/runs/netboot44-rxdrain-postfinal.sh >/opt/testharness/runs/netboot44-rxdrain-postfinal.lf.sh; chmod +x /opt/testharness/runs/netboot44-rxdrain-postfinal.lf.sh; nohup bash /opt/testharness/runs/netboot44-rxdrain-postfinal.lf.sh >/opt/testharness/runs/netboot44-rxdrain-watch.out 2>&1 </dev/null & echo $! >/opt/testharness/runs/netboot44-rxdrain-watch.pid; echo watcher_pid=$(cat /opt/testharness/runs/netboot44-rxdrain-watch.pid); head -3 /opt/testharness/runs/netboot44-rxdrain-postfinal.lf.sh'
 p=r.run(cmd,capture=True,check=False,timeout=10)
 print(p.stdout,p.stderr)
finally:r.close()
