import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
from pathlib import Path
r=th.Remote(th.HOST); r.start_master()
r.push(Path('.devin-tmp/netboot21-gbx-postfinal.sh'),'/opt/testharness/runs/netboot21-gbx-postfinal.sh')
p=r.run('chmod +x /opt/testharness/runs/netboot21-gbx-postfinal.sh && (nohup /opt/testharness/runs/netboot21-gbx-postfinal.sh >/opt/testharness/runs/netboot21-gbx-postfinal.sh.nohup 2>&1 </dev/null & echo postfinal_pid=$!)',capture=True,check=False,timeout=8)
print(p.stdout); print(p.stderr)
r.close()
