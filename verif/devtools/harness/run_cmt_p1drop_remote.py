#!/usr/bin/env python3
"""Remote runner for tb_g6lc_commit_p1drop_hyp8 (positive + 2 mutations)."""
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
    hyp / 'commit_stage.sv',
    root / 'verif/tb/core/tb_g6lc_commit_p1drop_hyp8.sv',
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
        '--top-module', 'tb_g6lc_commit_p1drop_hyp8',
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
assert p.returncode == 0 and 'PASS tb_g6lc_commit_p1drop_hyp8' in p.stdout, 'positive failed'

mut1_bin = build('mut_p1drop', ['-DG6LC_MUT_CMT_NO_P1_DROP'])
m1 = subprocess.run([str(mut1_bin)], capture_output=True, text=True, timeout=60)
(out / 'mut_p1drop.log').write_text(m1.stdout + m1.stderr)
print('MUT_P1DROP:', (m1.stdout + m1.stderr).strip()[:300])
assert m1.returncode != 0 and 'FAIL S1A_CMT_P1_DROP_BOTH' in (m1.stdout + m1.stderr), 'p1drop mutation not caught'

mut2_bin = build('mut_dirtyfs', ['-DG6LC_MUT_CMT_DROP_DIRTY_FS'])
m2 = subprocess.run([str(mut2_bin)], capture_output=True, text=True, timeout=60)
(out / 'mut_dirtyfs.log').write_text(m2.stdout + m2.stderr)
print('MUT_DIRTYFS:', (m2.stdout + m2.stderr).strip()[:300])
assert m2.returncode != 0 and 'FAIL S4_CMT_DROP_NO_DIRTY_FS' in (m2.stdout + m2.stderr), 'dirtyfs mutation not caught'

mut3_bin = build('mut_csrread', ['-DG6LC_MUT_CMT_CSR_READ_HOLD'])
m3 = subprocess.run([str(mut3_bin)], capture_output=True, text=True, timeout=60)
(out / 'mut_csrread.log').write_text(m3.stdout + m3.stderr)
print('MUT_CSRREAD:', (m3.stdout + m3.stderr).strip()[:300])
assert m3.returncode != 0 and 'FAIL S5_NO_HOLD_AFTER_CSR_READ' in (m3.stdout + m3.stderr), 'csrread mutation not caught'

mut4_bin = build('mut_csrp1', ['-DG6LC_MUT_CMT_NO_CSR_READ_P1'])
m4 = subprocess.run([str(mut4_bin)], capture_output=True, text=True, timeout=60)
(out / 'mut_csrp1.log').write_text(m4.stdout + m4.stderr)
print('MUT_CSRP1:', (m4.stdout + m4.stderr).strip()[:300])
assert m4.returncode != 0 and 'FAIL S6_CSR_READ_DUAL_ALU' in (m4.stdout + m4.stderr), 'csrp1 mutation not caught'

print('COMMIT_P1DROP_REMOTE_LEAF_PASS')
