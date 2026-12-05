#!/usr/bin/env python3
"""Remote runner for tb_g6lc_l3_pf_xpage_hyp8 (positive cross-page L3 PF continuation + disable mutant)."""
import os
import subprocess
from pathlib import Path

data = Path(os.environ['TH_DATA_DIR'])
out = Path(os.environ['TH_OUT_DIR'])
vlt_dir = Path(os.environ.get('HYP8_VERILATOR_DIR', '/opt/testharness/src/verilator-g6lc-clkskip'))
vlt = str(vlt_dir / 'bin/verilator')
env = dict(os.environ, VERILATOR_ROOT=str(vlt_dir), VPATH=str(vlt_dir / 'include'))

hyp_apu = data / 'coh-l2-retry' / 'hyp_apu'
tp      = data / 'coh-l2-retry' / 'tp'
tb_dir  = data / 'coh-l2-retry' / 'tb'

srcs = [
    tp / 'common_cells/src/cf_math_pkg.sv',
    tp / 'axi/src/axi_pkg.sv',
    tp / 'tech_cells_generic/src/rtl/tc_sram.sv',
    hyp_apu / 'l2_cache/g6lc_l2_pkg.sv',
    hyp_apu / 'l3_cache/g6lc_l3_pkg.sv',
    hyp_apu / 'l2_cache/g6lc_l2_tag.sv',
    hyp_apu / 'l2_cache/g6lc_l2_data.sv',
    hyp_apu / 'l2_cache/g6lc_l2_mshr.sv',
    hyp_apu / 'l2_cache/g6lc_l2_pf.sv',
    hyp_apu / 'l2_cache/g6lc_l2_wtrk.sv',
    hyp_apu / 'l2_cache/g6lc_l2_top.sv',
    hyp_apu / 'l3_cache/g6lc_l3_top.sv',
    tb_dir / 'tb_g6lc_l3_pf_xpage_hyp8.sv',
]

def run(name, extra=()):
    mdir = out / name
    cmd = [
        vlt, '--cc', '--main', '--exe', '--build', '-j', '8', '--timing', '--assert',
        '-CFLAGS', '-O0',
        '-Wno-fatal', '-Wno-TIMESCALEMOD', '-Wno-UNUSED', '-Wno-WIDTHTRUNC',
        '-Wno-WIDTHEXPAND', '-Wno-PINCONNECTEMPTY', '-Wno-CASEINCOMPLETE',
        '-Wno-UNOPTFLAT', '-Wno-DECLFILENAME', '-Werror-LATCH',
        f'-I{tp / "common_cells/include"}', f'-I{tp / "axi/include"}',
        *[str(s) for s in srcs],
        '--top-module', 'tb_g6lc_l3_pf_xpage_hyp8',
        '--Mdir', str(mdir), '-o', 'tb', *extra,
    ]
    r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=180)
    if r.returncode != 0:
        print((r.stdout + r.stderr)[-2500:])
        raise RuntimeError(f'build {name} failed rc={r.returncode}')
    return subprocess.run([str(mdir / 'tb'), '+pf_spacing=2'], capture_output=True, text=True, timeout=60)

p = run('pos', ['-DPF_MSHR_RESERVE_VAL=0'])
print('POS:', (p.stdout + p.stderr).strip())
assert p.returncode == 0 and 'PASS tb_g6lc_l3_pf_xpage_hyp8' in p.stdout, 'positive failed'

m = run('mut_no_xpage', ['-DPF_MSHR_RESERVE_VAL=0', '-DG6LC_MUT_PF_NO_XPAGE_CONTINUE'])
print('MUT_NO_XPAGE:', (m.stdout + m.stderr).strip()[:500])
assert m.returncode != 0 and 'FAIL L3_PF_XPAGE_EARLY_HITS' in (m.stdout + m.stderr), 'xpage mutation not caught'

print('L3_PF_XPAGE_RES0_REMOTE_LEAF_PASS')
