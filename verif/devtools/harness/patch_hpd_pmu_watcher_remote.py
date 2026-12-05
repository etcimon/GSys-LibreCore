import sys
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 r.push(Path('.devin-tmp/hpdautopf_pmu_watcher.sh'),'/opt/testharness/runs/hpdautopf-pmu-watcher.sh')
 st=r.run("pkill -f 'bash /opt/testharness/runs/hpdautopf-pmu-watcher.sh' 2>/dev/null; chmod +x /opt/testharness/runs/hpdautopf-pmu-watcher.sh; setsid /opt/testharness/runs/hpdautopf-pmu-watcher.sh </dev/null >/dev/null 2>&1 & echo PMU_WATCHER_PATCHED_RELAUNCHED",check=False,capture=True,timeout=10)
 print(st.stdout,st.stderr)
finally:r.close()
