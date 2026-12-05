#!/usr/bin/env python3
"""Full-cluster 4-core/8-hart hyp8-mc Verilator --lint-only elaboration check over all 1017 closure files."""
import os
import subprocess
from pathlib import Path

data = Path(os.environ['TH_DATA_DIR'])
out  = Path(os.environ['TH_OUT_DIR'])
roots = [m.parent for m in data.rglob('manifest.json')]
assert len(roots) == 1, f'expected 1 manifest, got {roots}'
root = roots[0]

vlt_dir = Path(os.environ.get('HYP8_VERILATOR_DIR', '/opt/testharness/src/verilator-g6lc-clkskip'))
vlt = str(vlt_dir / 'bin/verilator')
env = dict(os.environ,
           VERILATOR_ROOT=str(vlt_dir),
           CVA6_REPO_DIR=str(root),
           HYP_CORE_DIR=str(root / 'build-platform/workspace/hyp/hyp_redesign_core_8fo4'))

flist = root / 'verif/regress/remote/hyp8/Flist.hyp8_mc_sim'
vlt_cfg = root / 'verilator_config.vlt'
cmd = [
    vlt, '--lint-only', '--no-timing', '-Wall', '-Wno-fatal', '-Werror-LATCH',
    '-Wno-TIMESCALEMOD', '-Wno-UNUSED', '-Wno-WIDTHTRUNC', '-Wno-WIDTHEXPAND',
    '-Wno-PINCONNECTEMPTY', '-Wno-CASEINCOMPLETE', '-Wno-UNOPTFLAT', '-Wno-DECLFILENAME',
    '-Wno-BLKANDNBLK', '-Wno-SYNCASYNCNET', '-Wno-MULTIDRIVEN', '-Wno-IMPORTSTAR',
    '-Wno-PINMISSING', '-Wno-LITENDIAN',
    '-DG6LC_FETCH_B', '-DG6LC_HYP8_L3', '-DWT_DCACHE', '-DRISCV_FPU',
    str(vlt_cfg),
    '-f', str(flist),
    '--top-module', 'g6lc_testharness',
]
r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=900)
log = r.stdout + r.stderr
(out / 'lint.log').write_text(log)
err_lines = [l for l in log.splitlines() if '%Error' in l]
print(f'LINT rc={r.returncode} errors={len(err_lines)} total_lines={len(log.splitlines())}')
for l in err_lines[:30]:
    print(' ', l)
assert r.returncode == 0 and len(err_lines) == 0, f'hyp8-mc full-cluster lint failed rc={r.returncode}'
print('HYP8_MC_FULL_CLUSTER_LINT_PASS')
