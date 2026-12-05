#!/usr/bin/env python3
"""Syntax/elaboration smoke for the main-tree g6lc_l2_pf continuation change."""
import os
import subprocess
from pathlib import Path

data = Path(os.environ['TH_DATA_DIR'])
out = Path(os.environ['TH_OUT_DIR'])
vlt_dir = Path(os.environ.get('HYP8_VERILATOR_DIR', '/opt/testharness/src/verilator-g6lc-clkskip'))
vlt = str(vlt_dir / 'bin/verilator')
env = dict(os.environ, VERILATOR_ROOT=str(vlt_dir), VPATH=str(vlt_dir / 'include'))
src = data / 'coh-l2-test' / 'main_l2_pf' / 'g6lc_l2_pf.sv'
cmd = [vlt, '--lint-only', '--timing', '-Wno-fatal', '-Wno-DECLFILENAME', '--top-module', 'g6lc_l2_pf', str(src)]
r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=60)
print((r.stdout + r.stderr)[-3000:])
if r.returncode != 0:
    raise SystemExit(r.returncode)
print('MAIN_L2_PF_XPAGE_LINT_PASS')
