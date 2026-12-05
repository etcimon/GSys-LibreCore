#!/usr/bin/env python3
"""Remote runner for tb_g6lc_memdep_hyp8 (positive + G6LC_MUT_MEMDEP_FLUSH_WIPE)."""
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
    hyp / 'ooo/g6lc_memdep.sv',
    root / 'verif/tb/core/tb_g6lc_memdep_hyp8.sv',
]

def build(name, extra=()):
    mdir = out / name
    cmd = [
        vlt, '--cc', '--main', '--exe', '--build', '-j', '2', '--timing', '--assert',
        '-Wno-fatal', '-Wno-TIMESCALEMOD', '-Wno-UNUSED', '-Wno-WIDTHTRUNC',
        '-Wno-WIDTHEXPAND', '-Wno-PINCONNECTEMPTY', '-Wno-CASEINCOMPLETE',
        '-Wno-UNOPTFLAT', '-Wno-DECLFILENAME', '-Werror-LATCH',
        f'-I{hyp / "include"}', f'-I{hyp / "ooo"}',
        *[str(s) for s in srcs],
        '--top-module', 'tb_g6lc_memdep_hyp8',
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
assert p.returncode == 0 and 'PASS tb_g6lc_memdep_hyp8' in p.stdout, 'positive failed'

mut_bin = build('mut_wipe', ['-DG6LC_MUT_MEMDEP_FLUSH_WIPE'])
m = subprocess.run([str(mut_bin)], capture_output=True, text=True, timeout=60)
(out / 'mut_wipe.log').write_text(m.stdout + m.stderr)
print('MUT_WIPE:', (m.stdout + m.stderr).strip()[:300])
assert m.returncode != 0 and 'FAIL S1_LEARNED_SURVIVES_REPLAY_FLUSH' in (m.stdout + m.stderr), 'flush-wipe mutation not caught'

print('MEMDEP_REMOTE_LEAF_PASS')
