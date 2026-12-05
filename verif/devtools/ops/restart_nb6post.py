import sys
from pathlib import Path
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
rem=th.Remote('ovh_calltorch'); rem.start_master()
try:
    rem.run('pkill -f "/opt/testharness/runs/netboot6-postbuild.sh" 2>/dev/null || true', check=False, timeout=5)
    rem.push(Path('/mnt/e/cva6/.devin-tmp/netboot6-postbuild.sh'), '/opt/testharness/runs/netboot6-postbuild.sh')
    rem.run('chmod +x /opt/testharness/runs/netboot6-postbuild.sh; (nohup /opt/testharness/runs/netboot6-postbuild.sh >/opt/testharness/runs/netboot6-postbuild.nohup 2>&1 </dev/null & echo POSTBUILD_PID=$!)', timeout=5)
finally:
    rem.close()
