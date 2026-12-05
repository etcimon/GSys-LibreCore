#!/usr/bin/env python3
"""Remote diagnostic: L3 PF hit/useful sensitivity to demand spacing and quiet window."""
import os
import subprocess
from pathlib import Path

data = Path(os.environ['TH_DATA_DIR'])
out = Path(os.environ['TH_OUT_DIR'])
vlt_dir = Path(os.environ.get('HYP8_VERILATOR_DIR', '/opt/testharness/src/verilator-g6lc-clkskip'))
vlt = str(vlt_dir / 'bin/verilator')
env = dict(os.environ, VERILATOR_ROOT=str(vlt_dir), VPATH=str(vlt_dir / 'include'))
hyp_apu = data / 'coh-l2-test' / 'hyp_apu'
tp = data / 'coh-l2-test' / 'tp'
tb_dir = data / 'coh-l2-test' / 'tb'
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
    tb_dir / 'tb_g6lc_l3_pf_spacing_hyp8.sv',
]

def build(quiet, dist, maxout, mshr, res):
    mdir = out / f'x{mshr}r{res}d{dist}m{maxout}q{quiet}'
    cmd = [vlt, '--cc', '--main', '--exe', '--build', '-j', '4', '--timing', '--assert',
        '-CFLAGS', '-O0', '-Wno-fatal', '-Wno-TIMESCALEMOD', '-Wno-UNUSED', '-Wno-WIDTHTRUNC',
        '-Wno-WIDTHEXPAND', '-Wno-PINCONNECTEMPTY', '-Wno-CASEINCOMPLETE', '-Wno-UNOPTFLAT',
        '-Wno-DECLFILENAME', '-Werror-LATCH', f'-DPF_QUIET_VAL={quiet}', f'-DPF_DISTANCE_VAL={dist}', f'-DPF_MAX_OUT_VAL={maxout}', f'-DPF_MSHR_DEPTH_VAL={mshr}', f'-DPF_MSHR_RESERVE_VAL={res}',
        f'-I{tp / "common_cells/include"}', f'-I{tp / "axi/include"}', *[str(s) for s in srcs],
        '--top-module', 'tb_g6lc_l3_pf_spacing_hyp8', '--Mdir', str(mdir), '-o', 'tb']
    r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=180)
    if r.returncode != 0:
        print((r.stdout + r.stderr)[-2500:])
        raise RuntimeError(f'build x{mshr}r{res}d{dist}m{maxout}q{quiet} failed rc={r.returncode}')
    return mdir / 'tb'

for mshr, res, dist, maxout, quiet in ((4, 1, 4, 4, 2),):
    exe = build(quiet, dist, maxout, mshr, res)
    for spacing in (0, 2):
        p = subprocess.run([str(exe), f'+pf_spacing={spacing}'], capture_output=True, text=True, timeout=60)
        text = p.stdout + p.stderr
        for x in text.splitlines():
            if 'L3PF_USE_TRACE' in x:
                print(f's{spacing} ' + x)
        line = next((x for x in text.splitlines() if 'L3PF_SPACING_RES' in x), text.strip()[-240:])
        print(line)
        assert p.returncode == 0 and 'PASS tb_g6lc_l3_pf_spacing_hyp8' in text, f'x{mshr}r{res}d{dist}m{maxout}q{quiet}/s{spacing} failed'
print('L3PF_SPACING_REMOTE_DIAG_PASS')
