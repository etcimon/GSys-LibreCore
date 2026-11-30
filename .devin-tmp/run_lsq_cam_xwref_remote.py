#!/usr/bin/env python3
"""Remote runner for the direct g6lc_lsq_cam_bank cross-word reference regression."""
import os
import subprocess
from pathlib import Path

data = Path(os.environ['TH_DATA_DIR'])
out = Path(os.environ['TH_OUT_DIR'])
roots = [m.parent for m in data.rglob('manifest.json')]
assert len(roots) == 1, f'expected 1 manifest, got {roots}'
root = roots[0]
hyp = root / 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core'
vlt_dir = Path(os.environ.get('HYP8_VERILATOR_DIR', '/opt/testharness/src/verilator-g6lc-clkskip'))
vlt = str(vlt_dir / 'bin/verilator')
env = dict(os.environ, VERILATOR_ROOT=str(vlt_dir), VPATH=str(vlt_dir / 'include'))
srcs = [
    hyp / 'include/config_pkg.sv',
    hyp / 'include/build_config_pkg.sv',
    hyp / 'include/g6lc_hyp_pkg.sv',
    hyp / 'include/g6lc64_hyp8_mc_config_pkg.sv',
    hyp / 'include/riscv_pkg.sv',
    hyp / 'include/g6lc_core_pkg.sv',
    hyp / 'ooo/g6lc_lsq_cam_bank.sv',
    root / 'verif/tb/core/tb_g6lc_lsq_cam_xwref_hyp8.sv',
]
mdir = out / 'cam_xwref'
cmd = [
    vlt, '--cc', '--main', '--exe', '--build', '-j', '4', '--timing', '--assert',
    '-Wno-fatal', '-Wno-TIMESCALEMOD', '-Wno-UNUSED', '-Wno-WIDTHTRUNC',
    '-Wno-WIDTHEXPAND', '-Wno-PINCONNECTEMPTY', '-Wno-CASEINCOMPLETE',
    '-Wno-UNOPTFLAT', '-Wno-DECLFILENAME', '-Werror-LATCH',
    f'-I{hyp / "include"}', f'-I{hyp / "ooo"}',
    *[str(s) for s in srcs], '--top-module', 'tb_g6lc_lsq_cam_xwref_hyp8',
    '--Mdir', str(mdir), '-o', 'tb',
]
r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=180)
if r.returncode != 0:
    print((r.stdout + r.stderr)[-5000:])
    raise RuntimeError(f'build failed rc={r.returncode}')
p = subprocess.run([str(mdir / 'tb')], capture_output=True, text=True, timeout=60)
print((p.stdout + p.stderr).strip())
assert p.returncode == 0 and 'PASS tb_g6lc_lsq_cam_xwref_hyp8' in p.stdout
print('LSQ_CAM_XWREF_REMOTE_LEAF_PASS')
