#!/usr/bin/env python3
"""Remote runner for tb_g6lc_wt_dcctrl_rdreq_hyp8 (positive + G6LC_MUT_DCCTRL_IDLE_RD_STEAL)."""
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
    hyp / 'include/wt_cache_pkg.sv',
    hyp / 'cache_subsystem/wt_dcache_ctrl.sv',
    root / 'verif/tb/core/tb_g6lc_wt_dcctrl_rdreq_hyp8.sv',
]

def run(name, extra=()):
    mdir = out / name
    cmd = [
        vlt, '--cc', '--main', '--exe', '--build', '-j', '2', '--timing', '--assert',
        '-Wno-fatal', '-Wno-TIMESCALEMOD', '-Wno-UNUSED', '-Wno-WIDTHTRUNC',
        '-Wno-WIDTHEXPAND', '-Wno-PINCONNECTEMPTY', '-Wno-CASEINCOMPLETE',
        '-Wno-UNOPTFLAT', '-Wno-DECLFILENAME', '-Werror-LATCH',
        f'-I{hyp / "include"}', f'-I{hyp / "cache_subsystem"}',
        *[str(s) for s in srcs],
        '--top-module', 'tb_g6lc_wt_dcctrl_rdreq_hyp8',
        '--Mdir', str(mdir), '-o', 'tb', *extra,
    ]
    r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=180)
    if r.returncode != 0:
        print((r.stdout + r.stderr)[-2500:])
        raise RuntimeError(f'build {name} failed rc={r.returncode}')
    return subprocess.run([str(mdir / 'tb')], capture_output=True, text=True, timeout=60)

p = run('pos')
print('POS:', (p.stdout + p.stderr).strip())
assert p.returncode == 0 and 'PASS tb_g6lc_wt_dcctrl_rdreq_hyp8' in p.stdout, 'positive failed'

m = run('mut_steal', ['-DG6LC_MUT_DCCTRL_IDLE_RD_STEAL'])
print('MUT_STEAL:', (m.stdout + m.stderr).strip()[:250])
assert m.returncode != 0 and 'FAIL S2_IDLE_READV_YIELDS_RD_REQ' in (m.stdout + m.stderr), 'mutant not caught'

print('WT_DCCTRL_RDREQ_REMOTE_LEAF_PASS')
