#!/usr/bin/env python3
"""Stage closure-mc-disppipe with step-3 RTL + DISPPIPE define, launch witness build."""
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
    # inject the define into a local copy of dispatch, then push all four files
    src = (HYP / 'ooo/g6lc_ooo_dispatch.sv').read_bytes()
    marker = b'module g6lc_ooo_dispatch'
    assert marker in src
    injected = src.replace(marker, b'`define G6LC_HYP8_DISPPIPE 1\n' + marker, 1)
    tmp = ROOT / '.devin-tmp/g6lc_ooo_dispatch.disppipe.sv'
    tmp.write_bytes(injected)
    for local, rel in [
        (tmp, 'ooo/g6lc_ooo_dispatch.sv'),
        (HYP / 'issue_stage.sv', 'issue_stage.sv'),
        (HYP / 'scoreboard.sv', 'scoreboard.sv'),
        (HYP / 'sb_lifecycle.sv', 'sb_lifecycle.sv'),
    ]:
        rem.push(local, f'{CLS}/{rel}')
        print('pushed', rel)
    p = rem.run(
        f"grep -c G6LC_HYP8_DISPPIPE {CLS}/ooo/g6lc_ooo_dispatch.sv; "
        f"md5sum {CLS}/ooo/g6lc_ooo_dispatch.sv {CLS}/issue_stage.sv {CLS}/scoreboard.sv {CLS}/sb_lifecycle.sv | head -4",
        check=False, capture=True, timeout=60)
    print(p.stdout)
finally:
    rem.close()
