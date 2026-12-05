#!/usr/bin/env python3
"""Remote runner for tb_g6lc_sf_pagexor_hyp8 (positive + G6LC_MUT_SF_NO_PAGE_XOR)."""
import os
import subprocess
from pathlib import Path

data = Path(os.environ['TH_DATA_DIR'])
out = Path(os.environ['TH_OUT_DIR'])
vlt_dir = Path(os.environ.get('HYP8_VERILATOR_DIR', '/opt/testharness/src/verilator-g6lc-clkskip'))
vlt = str(vlt_dir / 'bin/verilator')
env = dict(os.environ, VERILATOR_ROOT=str(vlt_dir), VPATH=str(vlt_dir / 'include'))

hyp_apu = data / 'coh-l2-test' / 'hyp_apu'
tp      = data / 'coh-l2-test' / 'tp'
tb_dir  = data / 'coh-l2-test' / 'tb'

srcs = [
    tp / 'common_cells/src/cf_math_pkg.sv',
    tp / 'tech_cells_generic/src/rtl/tc_sram.sv',
    hyp_apu / 'coherence/g6lc_ooo_snoop_filter.sv',
    tb_dir / 'tb_g6lc_sf_pagexor_hyp8.sv',
]

def run(name, extra=()):
    mdir = out / name
    cmd = [
        vlt, '--cc', '--main', '--exe', '--build', '-j', '4', '--timing', '--assert',
        '-Wno-fatal', '-Wno-TIMESCALEMOD', '-Wno-UNUSED', '-Wno-WIDTHTRUNC',
        '-Wno-WIDTHEXPAND', '-Wno-PINCONNECTEMPTY', '-Wno-CASEINCOMPLETE',
        '-Wno-UNOPTFLAT', '-Wno-DECLFILENAME', '-Werror-LATCH',
        f'-I{tp / "common_cells/include"}',
        *[str(s) for s in srcs],
        '--top-module', 'tb_g6lc_sf_pagexor_hyp8',
        '--Mdir', str(mdir), '-o', 'tb', *extra,
    ]
    r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=180)
    if r.returncode != 0:
        print((r.stdout + r.stderr)[-2500:])
        raise RuntimeError(f'build {name} failed rc={r.returncode}')
    return subprocess.run([str(mdir / 'tb')], capture_output=True, text=True, timeout=60)

p = run('pos')
print('POS:', (p.stdout + p.stderr).strip())
assert p.returncode == 0 and 'PASS tb_g6lc_sf_pagexor_hyp8' in p.stdout, 'positive failed'

m = run('mut_noxor', ['-DG6LC_MUT_SF_NO_PAGE_XOR'])
print('MUT_NOXOR:', (m.stdout + m.stderr).strip()[:250])
assert m.returncode != 0 and 'FAIL S2_NO_4K_STACK_ALIAS' in (m.stdout + m.stderr), 'mutation not caught'

print('SF_PAGEXOR_REMOTE_LEAF_PASS')
