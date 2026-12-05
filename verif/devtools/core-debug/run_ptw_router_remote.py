#!/usr/bin/env python3
"""Remote runner for tb_g6lc_ptw_router_hyp8 (positive + 4 mutations: B1, B3, B4, B5)."""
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
    hyp / 'pmp/src/pmp_entry.sv',
    hyp / 'pmp/src/pmp.sv',
    hyp / 'g6lc_mmu/g6lc_tlb_miss_router.sv',
    hyp / 'g6lc_mmu/g6lc_ptw_leg_decode.sv',
    hyp / 'g6lc_mmu/g6lc_ptw.sv',
    root / 'verif/tb/core/tb_g6lc_ptw_router_hyp8.sv',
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
        '--top-module', 'tb_g6lc_ptw_router_hyp8',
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
print('POS:', (p.stdout + p.stderr).strip())
assert p.returncode == 0 and 'PASS tb_g6lc_ptw_router_hyp8' in p.stdout, 'positive failed'

muts = [
    ('mut_b1', '-DG6LC_MUT_MMU_ITLB_BLOCK_DHIT', 'FAIL B1_ITLB_NOT_BLOCKED_BY_DHIT'),
    ('mut_b3', '-DG6LC_MUT_PTW_PBMT_NONLEAF',    'FAIL B3_PBMT_NONLEAF_FAULTS'),
    ('mut_b4', '-DG6LC_MUT_PTW_NAPOT_POISON',    'FAIL B4_NAPOT_NO_TLB_POISON'),
    ('mut_b5', '-DG6LC_MUT_PTW_FLUSH_FILL',      'FAIL B5_FLUSH_SUPPRESSES_FILL'),
]
for name, flag, token in muts:
    b = build(name, [flag])
    m = subprocess.run([str(b)], capture_output=True, text=True, timeout=60)
    print(f'{name.upper()}:', (m.stdout + m.stderr).strip()[:250])
    assert m.returncode != 0 and token in (m.stdout + m.stderr), f'{name} not caught'

print('PTW_ROUTER_4BUG_REMOTE_PASS')
