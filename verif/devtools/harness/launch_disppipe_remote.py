#!/usr/bin/env python3
import sys
from pathlib import Path
ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'verif/regress/remote'))
import testharness_proxy as th
rem = th.Remote(th.HOST)
try:
    rem.start_master()
    rem.push(ROOT / '.devin-tmp/launch_disppipe.sh', '/opt/testharness/launch_disppipe.sh')
    p = rem.run("chmod +x /opt/testharness/launch_disppipe.sh && "
                "mkdir -p /opt/testharness/runs/hyp8-witness-disppipe/output && "
                "nohup setsid bash /opt/testharness/launch_disppipe.sh > /dev/null 2>&1 < /dev/null & "
                "echo LAUNCHED; sleep 3; ls /opt/testharness/runs/hyp8-witness-disppipe/output/ 2>/dev/null",
                check=False, capture=True, timeout=60)
    print(p.stdout)
finally:
    rem.close()
