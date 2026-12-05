#!/usr/bin/env python3
"""Remote runner for tb_g6lc_stq_zicclsm_hyp8 (positive, +oracle_negative, single-beat mutation)."""
import os
import subprocess
import sys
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
    hyp / 'ooo/g6lc_ooo_pkg.sv',
    hyp / 'stb_insert.sv',
    hyp / 'stb_commit.sv',
    hyp / 'stb_drain.sv',
    hyp / 'stb_fwd.sv',
    hyp / 'store_buffer.sv',
    root / 'verif/tb/core/tb_g6lc_stq_zicclsm_hyp8.sv',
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
        '--top-module', 'tb_g6lc_stq_zicclsm_hyp8',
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
assert p.returncode == 0 and 'PASS tb_g6lc_stq_zicclsm_hyp8' in p.stdout, 'positive failed'

n = subprocess.run([str(pos_bin), '+oracle_negative'], capture_output=True, text=True, timeout=60)
(out / 'neg.log').write_text(n.stdout + n.stderr)
print('NEG:', (n.stdout + n.stderr).strip()[-300:])
assert n.returncode != 0 and 'STQ_ZICCLSM_' in (n.stdout + n.stderr), 'oracle negative did not fail'

mut_bin = build('mut', ['-DG6LC_MUT_STQ_ZICCLSM_SINGLE_BEAT'])
m = subprocess.run([str(mut_bin), '+verilator+noassert'], capture_output=True, text=True, timeout=60)
(out / 'mut.log').write_text(m.stdout + m.stderr)
print('MUT_ZICCLSM:', (m.stdout + m.stderr).strip()[-300:])
assert m.returncode != 0 and 'STQ_ZICCLSM_' in (m.stdout + m.stderr), 'mutation not caught'

mut2_bin = build('mut_b2b', ['-DG6LC_MUT_STQ_NO_B2B_COMMIT'])
m2 = subprocess.run([str(mut2_bin)], capture_output=True, text=True, timeout=60)
(out / 'mut_b2b.log').write_text(m2.stdout + m2.stderr)
print('MUT_B2B:', (m2.stdout + m2.stderr).strip()[-300:])
assert m2.returncode != 0 and 'STQ_B2B_COMMIT_STALL' in (m2.stdout + m2.stderr), 'b2b mutation not caught'

mut3_bin = build('mut_pend2fwd', ['-DG6LC_MUT_STQ_NO_PEND2_FWD'])
m3 = subprocess.run([str(mut3_bin)], capture_output=True, text=True, timeout=60)
(out / 'mut_pend2fwd.log').write_text(m3.stdout + m3.stderr)
print('MUT_PEND2FWD:', (m3.stdout + m3.stderr).strip()[-300:])
assert m3.returncode != 0 and 'STQ_PEND2_FWD_STALE' in (m3.stdout + m3.stderr), 'pend2 fwd mutation not caught'

mut4_bin = build('mut_rvfi_b1', ['-DG6LC_MUT_STQ_RVFI_BEAT1_OVERWRITE'])
m4 = subprocess.run([str(mut4_bin)], capture_output=True, text=True, timeout=60)
(out / 'mut_rvfi_b1.log').write_text(m4.stdout + m4.stderr)
print('MUT_RVFI_B1:', (m4.stdout + m4.stderr).strip()[-300:])
assert m4.returncode != 0 and 'STQ_RVFI_BEAT1_SUPPRESS' in (m4.stdout + m4.stderr), 'rvfi beat1 mutation not caught'

print('STQ_ZICCLSM_REMOTE_LEAF_PASS')
