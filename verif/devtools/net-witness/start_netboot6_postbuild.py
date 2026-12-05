import sys
from pathlib import Path
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
rem=th.Remote('ovh_calltorch'); rem.start_master()
try:
    rem.run('mkdir -p /opt/testharness/runs', timeout=10)
    rem.push(Path('/mnt/e/cva6/.devin-tmp/netboot6-postbuild.sh'), '/opt/testharness/runs/netboot6-postbuild.sh')
    rem.run('chmod +x /opt/testharness/runs/netboot6-postbuild.sh; if ! pgrep -f "netboot6-postbuild.sh" >/dev/null; then nohup /opt/testharness/runs/netboot6-postbuild.sh >/opt/testharness/runs/netboot6-postbuild.nohup 2>&1 & echo $!; fi', timeout=10)
finally:
    rem.close()
