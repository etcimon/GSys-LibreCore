#!/usr/bin/env python3
"""Remote runner for tb_g6lc_lsq_zicclsm_hyp8 (Bugs #1-#3 + 2 mutants) & tb_g6lc_ras_depth_hyp8 (Bug #5 + mutant)."""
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

base_pkgs = [
    hyp / 'include/config_pkg.sv',
    hyp / 'include/build_config_pkg.sv',
    hyp / 'include/g6lc_hyp_pkg.sv',
    hyp / 'include/g6lc64_hyp8_mc_config_pkg.sv',
    hyp / 'include/riscv_pkg.sv',
    hyp / 'include/g6lc_core_pkg.sv',
    hyp / 'ooo/g6lc_ooo_pkg.sv',
]

lsq_srcs = base_pkgs + [
    hyp / 'ooo/g6lc_lsq_event.sv',
    hyp / 'ooo/g6lc_lsq_slot.sv',
    hyp / 'ooo/g6lc_lsq_cam_bank.sv',
    hyp / 'ooo/g6lc_lsq_age.sv',
    hyp / 'ooo/g6lc_lsq_reduce.sv',
    hyp / 'ooo/g6lc_lsq_verdict.sv',
    hyp / 'ooo/g6lc_lsq_release.sv',
    hyp / 'ooo/g6lc_lsq.sv',
    root / 'verif/tb/core/tb_g6lc_lsq_zicclsm_hyp8.sv',
]

ras_srcs = base_pkgs[:-1] + [
    hyp / 'frontend/ras.sv',
    root / 'verif/tb/core/tb_g6lc_ras_depth_hyp8.sv',
]

def run(name, top, srcs, extra=()):
    mdir = out / name
    cmd = [
        vlt, '--cc', '--main', '--exe', '--build', '-j', '4', '--timing', '--assert',
        '-Wno-fatal', '-Wno-TIMESCALEMOD', '-Wno-UNUSED', '-Wno-WIDTHTRUNC',
        '-Wno-WIDTHEXPAND', '-Wno-PINCONNECTEMPTY', '-Wno-CASEINCOMPLETE',
        '-Wno-UNOPTFLAT', '-Wno-DECLFILENAME', '-Werror-LATCH',
        f'-I{hyp / "include"}', f'-I{hyp / "ooo"}', f'-I{hyp / "frontend"}',
        *[str(s) for s in srcs],
        '--top-module', top,
        '--Mdir', str(mdir), '-o', 'tb', *extra,
    ]
    r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=180)
    if r.returncode != 0:
        filtered = [ln for ln in (r.stdout + r.stderr).splitlines() if 'verilated_std' not in ln]
        print('\n'.join(filtered[-100:]))
        raise RuntimeError(f'build {name} failed rc={r.returncode}')
    return subprocess.run([str(mdir / 'tb')], capture_output=True, text=True, timeout=60)

p1 = run('lsq_pos', 'tb_g6lc_lsq_zicclsm_hyp8', lsq_srcs)
print('LSQ_POS:', (p1.stdout + p1.stderr).strip())
assert p1.returncode == 0 and 'PASS tb_g6lc_lsq_zicclsm_hyp8' in p1.stdout, 'lsq pos failed'

m1 = run('lsq_mut_xw', 'tb_g6lc_lsq_zicclsm_hyp8', lsq_srcs, ['-DG6LC_MUT_LSQ_NO_ZICCLSM_CROSSWORD'])
print('LSQ_MUT_XW:', (m1.stdout + m1.stderr).strip()[:250])
assert m1.returncode != 0 and 'FAIL S1_CROSSWORD_ST_LD_REPLAY' in (m1.stdout + m1.stderr), 'xw mutant not caught'

m2 = run('lsq_mut_xl', 'tb_g6lc_lsq_zicclsm_hyp8', lsq_srcs, ['-DG6LC_MUT_LSQ_NO_CROSSLINE_MOD'])
print('LSQ_MUT_XL:', (m2.stdout + m2.stderr).strip()[:250])
assert m2.returncode != 0 and 'FAIL S3_CROSSLINE_MOD_REPLAY' in (m2.stdout + m2.stderr), 'xl mutant not caught'

p2 = run('ras_pos', 'tb_g6lc_ras_depth_hyp8', ras_srcs)
print('RAS_POS:', (p2.stdout + p2.stderr).strip())
assert p2.returncode == 0 and 'PASS tb_g6lc_ras_depth_hyp8' in p2.stdout, 'ras pos failed'

m3 = run('ras_mut_dn', 'tb_g6lc_ras_depth_hyp8', ras_srcs, ['-DG6LC_MUT_RAS_NO_GENERAL_DEPTH'])
print('RAS_MUT_DN:', (m3.stdout + m3.stderr).strip()[:250])
assert m3.returncode != 0 and 'FAIL S1_PUSH_VALID' in (m3.stdout + m3.stderr), 'ras mutant not caught'

print('LSQ_RAS_5BUG_REMOTE_LEAF_PASS')
