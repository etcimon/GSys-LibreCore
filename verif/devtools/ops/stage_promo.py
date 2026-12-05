#!/usr/bin/env python3
"""Stage closure-mc-disppipe with promoted RTL (pipelining now default, memdep fix), launch promo build."""
import sys
from pathlib import Path
ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'verif/regress/remote'))
import testharness_proxy as th

HYP = ROOT / 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core'
CLS = '/opt/testharness/src/closure-mc-disppipe/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core'

rem = th.Remote(th.HOST)
try:
    rem.start_master()
    for rel in ['ooo/g6lc_ooo_dispatch.sv', 'ooo/g6lc_memdep.sv', 'issue_stage.sv', 'scoreboard.sv', 'sb_lifecycle.sv']:
        rem.push(HYP / rel, f'{CLS}/{rel}')
        print('pushed', rel)
    # confirm the pushed dispatch has no stale define injection and the inversion is present
    p = rem.run(f"grep -c 'G6LC_HYP8_DISPPIPE 1' {CLS}/ooo/g6lc_ooo_dispatch.sv; grep -c 'G6LC_MUT_OOO_DISP_SERIAL' {CLS}/ooo/g6lc_ooo_dispatch.sv", check=False, capture=True, timeout=30)
    print('injection-count/inversion-count:', p.stdout.strip().replace(chr(10), '/'))
    # launch script with promo run tag
    launch = (ROOT / '.devin-tmp/launch_disppipe.sh').read_text().replace('hyp8-witness-disppipe', 'hyp8-witness-promo')
    tmp = ROOT / '.devin-tmp/launch_promo.sh'
    tmp.write_text(launch)
    rem.push(tmp, '/opt/testharness/launch_promo.sh')
    p = rem.run("chmod +x /opt/testharness/launch_promo.sh && "
                "mkdir -p /opt/testharness/runs/hyp8-witness-promo/output && "
                "nohup setsid bash /opt/testharness/launch_promo.sh > /dev/null 2>&1 < /dev/null & "
                "echo LAUNCHED", check=False, capture=True, timeout=60)
    print(p.stdout)
finally:
    rem.close()
