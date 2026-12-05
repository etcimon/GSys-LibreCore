#!/usr/bin/env python3
"""Remote runner for tb_g6lc_bp_loop_hyp8 (positive + 2 mutants: SLOT0_ONLY & WRAP_TRIP)."""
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
    hyp / 'frontend/g6lc_bp_loop.sv',
    root / 'verif/tb/core/tb_g6lc_bp_loop_hyp8.sv',
]

def run(name, extra=()):
    mdir = out / name
    cmd = [
        vlt, '--cc', '--main', '--exe', '--build', '-j', '2', '--timing', '--assert',
        '-Wno-fatal', '-Wno-TIMESCALEMOD', '-Wno-UNUSED', '-Wno-WIDTHTRUNC',
        '-Wno-WIDTHEXPAND', '-Wno-PINCONNECTEMPTY', '-Wno-CASEINCOMPLETE',
        '-Wno-UNOPTFLAT', '-Wno-DECLFILENAME', '-Werror-LATCH',
        f'-I{hyp / "include"}', f'-I{hyp / "frontend"}',
        *[str(s) for s in srcs],
        '--top-module', 'tb_g6lc_bp_loop_hyp8',
        '--Mdir', str(mdir), '-o', 'tb', *extra,
    ]
    r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=180)
    if r.returncode != 0:
        print((r.stdout + r.stderr)[-2500:])
        raise RuntimeError(f'build {name} failed rc={r.returncode}')
    return subprocess.run([str(mdir / 'tb')], capture_output=True, text=True, timeout=60)

p = run('pos')
print('POS:', (p.stdout + p.stderr).strip())
assert p.returncode == 0 and 'PASS tb_g6lc_bp_loop_hyp8' in p.stdout, 'positive failed'

m1 = run('mut_slot0', ['-DG6LC_MUT_BP_LOOP_SLOT0_ONLY'])
print('MUT_SLOT0:', (m1.stdout + m1.stderr).strip()[:250])
assert m1.returncode != 0 and 'FAIL S1_SLOT2_PRED_EXIT' in (m1.stdout + m1.stderr), 'slot0 mutant not caught'

m2 = run('mut_wrap', ['-DG6LC_MUT_BP_LOOP_WRAP_TRIP'])
print('MUT_WRAP:', (m2.stdout + m2.stderr).strip()[:250])
assert m2.returncode != 0 and 'FAIL S3_LONG_LOOP_NO_BOGUS_WRAP' in (m2.stdout + m2.stderr), 'wrap mutant not caught'

m3 = run('mut_short', ['-DG6LC_MUT_BP_LOOP_LOW_CONF_SHORT'])
print('MUT_SHORT:', (m3.stdout + m3.stderr).strip()[:250])
assert m3.returncode != 0 and 'FAIL S4_SHORT_LOOP_YIELDS_TO_TAGE' in (m3.stdout + m3.stderr), 'short mutant not caught'

print('BP_LOOP_REMOTE_LEAF_PASS')
