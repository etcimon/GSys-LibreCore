import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
from pathlib import Path
r=th.Remote('ovh_calltorch')
try:
    r.push(Path('/mnt/e/cva6/.devin-tmp/netboot22-gbxtrain-postfinal.sh'), '/opt/testharness/runs/netboot22-gbxtrain-postfinal.sh')
    r.run('chmod +x /opt/testharness/runs/netboot22-gbxtrain-postfinal.sh; mkdir -p /opt/testharness/runs; nohup /opt/testharness/runs/netboot22-gbxtrain-postfinal.sh >/opt/testharness/runs/netboot22-gbxtrain-postfinal.nohup 2>&1 & echo $!', check=False)
finally:
    r.close()
