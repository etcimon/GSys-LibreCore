#!/usr/bin/env python3
"""Remote runner for tb_g6lc_rvfi_n1n2_hyp8 (positive + 2 mutants: DROP_ITI & NO_LR_RMASK)."""
import os
import subprocess
from pathlib import Path

data = Path(os.environ['TH_DATA_DIR'])
out = Path(os.environ['TH_OUT_DIR'])
roots = [m.parent for m in data.rglob('manifest.json')]
assert len(roots) == 1, f'expected 1 manifest, got {roots}'
root = roots[0]
hyp = root / 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core'
apu = root / 'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4'
vlt_dir = Path(os.environ.get('HYP8_VERILATOR_DIR', '/opt/testharness/src/verilator-g6lc-clkskip'))
vlt = str(vlt_dir / 'bin/verilator')
env = dict(os.environ, VERILATOR_ROOT=str(vlt_dir), VPATH=str(vlt_dir / 'include'))

# Find g6lc_rvfi_pkg.sv inside closure
rvfi_pkgs = list(root.rglob('*rvfi_pkg.sv'))
rvfi_pkg = [p for p in rvfi_pkgs if 'g6lc_rvfi_pkg' in p.name or 'cva6_rvfi_pkg' in p.name]
print('rvfi_pkg:', rvfi_pkg)

srcs = [
    hyp / 'include/config_pkg.sv',
    hyp / 'include/build_config_pkg.sv',
    hyp / 'include/g6lc_hyp_pkg.sv',
    hyp / 'include/g6lc64_hyp8_mc_config_pkg.sv',
    hyp / 'include/riscv_pkg.sv',
    hyp / 'include/g6lc_core_pkg.sv',
    *(rvfi_pkg[:1]),
    apu / 'third_party/core/g6lc_rvfi.sv',
    root / 'verif/tb/core/tb_g6lc_rvfi_n1n2_hyp8.sv',
]

def run(name, extra=()):
    mdir = out / name
    cmd = [
        vlt, '--cc', '--main', '--exe', '--build', '-j', '2', '--timing', '--assert',
        '-Wno-fatal', '-Wno-TIMESCALEMOD', '-Wno-UNUSED', '-Wno-WIDTHTRUNC',
        '-Wno-WIDTHEXPAND', '-Wno-PINCONNECTEMPTY', '-Wno-CASEINCOMPLETE',
        '-Wno-UNOPTFLAT', '-Wno-DECLFILENAME', '-Werror-LATCH',
        f'-I{hyp / "include"}',
        *[str(s) for s in srcs],
        '--top-module', 'tb_g6lc_rvfi_n1n2_hyp8',
        '--Mdir', str(mdir), '-o', 'tb', *extra,
    ]
    r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=180)
    if r.returncode != 0:
        print((r.stdout + r.stderr)[-2500:])
        raise RuntimeError(f'build {name} failed rc={r.returncode}')
    return subprocess.run([str(mdir / 'tb')], capture_output=True, text=True, timeout=60)

p = run('pos')
print('POS:', (p.stdout + p.stderr).strip())
assert p.returncode == 0 and 'PASS tb_g6lc_rvfi_n1n2_hyp8' in p.stdout, 'positive failed'

m1 = run('mut_drop_iti', ['-DG6LC_MUT_RVFI_DROP_ITI'])
print('MUT_DROP_ITI:', (m1.stdout + m1.stderr).strip()[:250])
assert m1.returncode != 0 and 'FAIL S1_DROP_SUPPRESSES_ITI' in (m1.stdout + m1.stderr), 'drop_iti mutant not caught'

m2 = run('mut_no_lr_rmask', ['-DG6LC_MUT_RVFI_NO_LR_RMASK'])
print('MUT_NO_LR_RMASK:', (m2.stdout + m2.stderr).strip()[:250])
assert m2.returncode != 0 and 'FAIL S2_LR_RMASK_SET' in (m2.stdout + m2.stderr), 'lr_rmask mutant not caught'

print('RVFI_N1N2_REMOTE_LEAF_PASS')
