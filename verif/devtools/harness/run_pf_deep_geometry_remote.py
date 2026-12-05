#!/usr/bin/env python3
"""Remote leaf matrix: redundant-rearm control vs no-redundant-rearm experiment."""
import os
import subprocess
from pathlib import Path

data = Path(os.environ['TH_DATA_DIR'])
out = Path(os.environ['TH_OUT_DIR'])
vlt_dir = Path(os.environ.get('HYP8_VERILATOR_DIR', '/opt/testharness/src/verilator-g6lc-clkskip'))
vlt = str(vlt_dir / 'bin/verilator')
env = dict(os.environ, VERILATOR_ROOT=str(vlt_dir), VPATH=str(vlt_dir / 'include'))
root = data / 'coh-l2-hitmax'
hyp_apu = root / 'hyp_apu'
tp = root / 'tp'
tb_dir = root / 'tb'
srcs = [
    tp / 'common_cells/src/cf_math_pkg.sv', tp / 'axi/src/axi_pkg.sv',
    tp / 'tech_cells_generic/src/rtl/tc_sram.sv',
    hyp_apu / 'l2_cache/g6lc_l2_pkg.sv', hyp_apu / 'l3_cache/g6lc_l3_pkg.sv',
    hyp_apu / 'l2_cache/g6lc_l2_tag.sv', hyp_apu / 'l2_cache/g6lc_l2_data.sv',
    hyp_apu / 'l2_cache/g6lc_l2_mshr.sv', hyp_apu / 'l2_cache/g6lc_l2_pf.sv',
    hyp_apu / 'l2_cache/g6lc_l2_wtrk.sv', hyp_apu / 'l2_cache/g6lc_l2_top.sv',
    hyp_apu / 'l3_cache/g6lc_l3_top.sv', tb_dir / 'tb_g6lc_l3_pf_pipe_hyp8.sv',
]

def build(dist, maxout, mshr, quiet, norearm, memlat=4):
    name = f'd{dist}o{maxout}m{mshr}q{quiet}l{memlat}' + ('nr' if norearm else 'rr')
    mdir = out / name
    cmd = [vlt, '--cc', '--main', '--exe', '--build', '-j', '2', '--timing', '--assert',
        '-CFLAGS', '-O0', '-Wno-fatal', '-Wno-TIMESCALEMOD', '-Wno-UNUSED', '-Wno-WIDTHTRUNC',
        '-Wno-WIDTHEXPAND', '-Wno-PINCONNECTEMPTY', '-Wno-CASEINCOMPLETE', '-Wno-UNOPTFLAT',
        '-Wno-DECLFILENAME', '-Werror-LATCH',
        f'-DPF_QUIET_VAL={quiet}', f'-DPF_DISTANCE_VAL={dist}', f'-DPF_MAX_OUT_VAL={maxout}',
        f'-DPF_MSHR_DEPTH_VAL={mshr}', '-DPF_MSHR_RESERVE_VAL=1', f'-DMEM_LAT_VAL={memlat}',
        f'-I{tp / "common_cells/include"}', f'-I{tp / "axi/include"}', *[str(s) for s in srcs],
        '--top-module', 'tb_g6lc_l3_pf_pipe_hyp8', '--Mdir', str(mdir), '-o', 'tb']
    if norearm:
        cmd.insert(-4, '-DG6LC_MUT_PF_NO_REDUNDANT_REARM')
    r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=240)
    if r.returncode != 0:
        print((r.stdout + r.stderr)[-3000:])
        raise RuntimeError(f'build {name} failed rc={r.returncode}')
    return mdir / 'tb'

configs = [
    (4,4,4,2,True,4),
    (8,8,4,0,True,4),
    (8,4,4,0,True,4),
    (12,12,4,0,True,4),
    (16,16,4,0,True,4),
    (16,16,8,0,True,4),
    (8,8,4,2,True,4),
]
for dist, maxout, mshr, quiet, nr, memlat in configs:
    exe = build(dist, maxout, mshr, quiet, nr, memlat)
    for spacing in (0,2,8):
        p = subprocess.run([str(exe), f'+pf_spacing={spacing}'], capture_output=True, text=True, timeout=60)
        text = p.stdout + p.stderr
        line = next((x for x in text.splitlines() if 'L3PF_SPACING_RES' in x), text.strip()[-240:])
        print(('NOREARM' if nr else 'REARM  ') + f' d{dist}o{maxout}m{mshr}q{quiet}l{memlat} ' + line + f' rc={p.returncode}')
print('L3PF_DEEP_GEOMETRY_DONE')
