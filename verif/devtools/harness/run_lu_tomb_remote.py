#!/usr/bin/env python3
"""Remote runner for tb_g6lc_lu_tomb_hyp8 (positive + G6LC_MUT_LU_SERIAL_TOMB)."""
import os
import subprocess
from pathlib import Path

data = Path(os.environ['TH_DATA_DIR'])
out = Path(os.environ['TH_OUT_DIR'])
roots = [m.parent for m in data.rglob('manifest.json')]
assert len(roots) == 1, f'expected 1 manifest, got {roots}'
root = roots[0]
hyp = root / 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core'
tp = root / 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/third_party/vendor/pulp-platform'
vlt_dir = Path(os.environ.get('HYP8_VERILATOR_DIR', '/opt/testharness/src/verilator-g6lc-clkskip'))
vlt = str(vlt_dir / 'bin/verilator')
env = dict(os.environ, VERILATOR_ROOT=str(vlt_dir), VPATH=str(vlt_dir / 'include'))

srcs = [
    tp / 'common_cells/src/cf_math_pkg.sv',
    hyp / 'hyp_cells/g6lc_hyp_lzc.sv',
    hyp / 'include/config_pkg.sv',
    hyp / 'include/build_config_pkg.sv',
    hyp / 'include/g6lc_hyp_pkg.sv',
    hyp / 'include/g6lc64_hyp8_mc_config_pkg.sv',
    hyp / 'include/riscv_pkg.sv',
    hyp / 'include/g6lc_core_pkg.sv',
    hyp / 'g6lc_lu_result.sv',
    hyp / 'load_unit.sv',
    root / 'verif/tb/core/tb_g6lc_lu_tomb_hyp8.sv',
]

def build(name, extra=()):
    mdir = out / name
    cmd = [
        vlt, '--cc', '--main', '--exe', '--build', '-j', '2', '--timing', '--assert',
        '-Wno-fatal', '-Wno-TIMESCALEMOD', '-Wno-UNUSED', '-Wno-WIDTHTRUNC',
        '-Wno-WIDTHEXPAND', '-Wno-PINCONNECTEMPTY', '-Wno-CASEINCOMPLETE',
        '-Wno-UNOPTFLAT', '-Wno-DECLFILENAME', '-Werror-LATCH', '-DG6LC_FETCH_B',
        f'-I{hyp / "include"}', f'-I{hyp / "ooo"}',
        *[str(s) for s in srcs],
        '--top-module', 'tb_g6lc_lu_tomb_hyp8',
        '--Mdir', str(mdir), '-o', 'tb', *extra,
    ]
    r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=180)
    (out / f'{name}.build.log').write_text(r.stdout + r.stderr)
    if r.returncode != 0:
        print((r.stdout + r.stderr)[-3000:])
        raise RuntimeError(f'build {name} failed rc={r.returncode}')
    return mdir / 'tb'

pos_bin = build('pos')
p = subprocess.run([str(pos_bin)], capture_output=True, text=True, timeout=60)
(out / 'pos.log').write_text(p.stdout + p.stderr)
print('POS:', (p.stdout + p.stderr).strip())
assert p.returncode == 0 and 'PASS tb_g6lc_lu_tomb_hyp8' in p.stdout, 'positive failed'

mut_bin = build('mut_serial', ['-DG6LC_MUT_LU_SERIAL_TOMB'])
m = subprocess.run([str(mut_bin)], capture_output=True, text=True, timeout=60)
(out / 'mut_serial.log').write_text(m.stdout + m.stderr)
print('MUT_SERIAL:', (m.stdout + m.stderr).strip()[:300])
assert m.returncode != 0 and 'FAIL S1_CONCURRENT_TOMB_DRAIN' in (m.stdout + m.stderr), 'serial-tomb mutation not caught'

print('LU_TOMB_REMOTE_LEAF_PASS')
