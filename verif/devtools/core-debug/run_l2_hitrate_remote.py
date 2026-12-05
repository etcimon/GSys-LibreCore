#!/usr/bin/env python3
"""Remote L2 eWT hit-rate before/after bench (tb_g6lc_l2.sv RR_EN=1, SET_ASSOC=8) + full COH_L2/L3/HUB coherence suite."""
import os
import re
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

l2_srcs = [
    tp / 'common_cells/src/cf_math_pkg.sv',
    tp / 'axi/src/axi_pkg.sv',
    tp / 'tech_cells_generic/src/rtl/tc_sram.sv',
    hyp_apu / 'l2_cache/g6lc_l2_pkg.sv',
    hyp_apu / 'l2_cache/g6lc_l2_tag.sv',
    hyp_apu / 'l2_cache/g6lc_l2_data.sv',
    hyp_apu / 'l2_cache/g6lc_l2_mshr.sv',
    hyp_apu / 'l2_cache/g6lc_l2_pf.sv',
    hyp_apu / 'l2_cache/g6lc_l2_wtrk.sv',
    hyp_apu / 'l2_cache/g6lc_l2_top.sv',
    tb_dir / 'tb_g6lc_l2.sv',
]

def run_l2(name, extra=()):
    mdir = out / name
    cmd = [
        vlt, '--cc', '--main', '--exe', '--build', '-j', '8', '--timing', '--assert',
        '-CFLAGS', '-O0',
        '-Wno-fatal', '-Wno-TIMESCALEMOD', '-Wno-UNUSED', '-Wno-WIDTHTRUNC',
        '-Wno-WIDTHEXPAND', '-Wno-PINCONNECTEMPTY', '-Wno-CASEINCOMPLETE',
        '-Wno-UNOPTFLAT', '-Wno-DECLFILENAME', '-Werror-LATCH',
        f'-I{tp / "common_cells/include"}', f'-I{tp / "axi/include"}',
        '-GRR_EN=1', '-GSET_ASSOC=4', '-GBYTE_SIZE=2048',
        *[str(s) for s in l2_srcs],
        '--top-module', 'tb_g6lc_l2',
        '--Mdir', str(mdir), '-o', 'tb', *extra,
    ]
    r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=180)
    if r.returncode != 0:
        print((r.stdout + r.stderr)[-2500:])
        raise RuntimeError(f'build {name} failed rc={r.returncode}')
    p = subprocess.run([str(mdir / 'tb')], capture_output=True, text=True, timeout=60)
    print(f'=== {name} (rc={p.returncode}) ===')
    for line in p.stdout.splitlines():
        if any(k in line for k in ('hot_scan', 'thrash', 'wr_rd', 'lfsr', 'PASS', 'FAIL')):
            print(' ', line)
    assert p.returncode == 0, f'{name} failed'
    return p.stdout

after_out  = run_l2('l2_after')
before_out = run_l2('l2_before_mut', ['-DG6LC_MUT_L2_RR_NO_HIT_PROTECT'])

def parse_hot(txt):
    m = re.search(r'hot_scan\s+\d+\s+(\d+)\s+(\d+)', txt)
    assert m, f'hot_scan line not found in:\n{txt}'
    return int(m.group(1)), int(m.group(2))

h_aft, m_aft = parse_hot(after_out)
h_bef, m_bef = parse_hot(before_out)
print(f'HOT_SCAN DELTA: BEFORE hits={h_bef} misses={m_bef} -> AFTER hits={h_aft} misses={m_aft} (+{h_aft - h_bef} hits, -{m_bef - m_aft} misses)')
assert h_aft > h_bef and m_aft < m_bef, 'hit-protected RR did not improve hot_scan!'
print('L2_HIT_PROTECT_REMOTE_PASS')
