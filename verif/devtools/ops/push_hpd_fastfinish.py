import sys
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 r.push(Path('.devin-tmp/hpd_fastfinish_remote.sh'),'/opt/testharness/runs/hpd_fastfinish_remote.sh')
 st=r.run('chmod +x /opt/testharness/runs/hpd_fastfinish_remote.sh; /opt/testharness/runs/hpd_fastfinish_remote.sh',check=False,capture=True,timeout=10)
 print(st.stdout,st.stderr)
finally:r.close()
