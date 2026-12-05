#!/usr/bin/env python3
"""Remote leaf matrix for hit-gated watermark initial-window/refill variants."""
import os
import subprocess
from pathlib import Path

data = Path(os.environ['TH_DATA_DIR'])
out = Path(os.environ['TH_OUT_DIR'])
vlt_dir = Path(os.environ.get('HYP8_VERILATOR_DIR', '/opt/testharness/src/verilator-g6lc-clkskip'))
vlt = str(vlt_dir / 'bin/verilator')
env = dict(os.environ, VERILATOR_ROOT=str(vlt_dir), VPATH=str(vlt_dir / 'include'))
root = data / 'coh-l2-hitmax-wmv'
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

def build(label, extra_defs, dist=8, maxout=8, mshr=4, res=1, quiet=0, memlat=4):
    name = f'{label}_d{dist}o{maxout}m{mshr}q{quiet}l{memlat}'
    mdir = out / name
    cmd = [vlt, '--cc', '--main', '--exe', '--build', '-j', '2', '--timing', '--assert',
        '-CFLAGS', '-O0', '-Wno-fatal', '-Wno-TIMESCALEMOD', '-Wno-UNUSED', '-Wno-WIDTHTRUNC',
        '-Wno-WIDTHEXPAND', '-Wno-PINCONNECTEMPTY', '-Wno-CASEINCOMPLETE', '-Wno-UNOPTFLAT',
        '-Wno-DECLFILENAME', '-Werror-LATCH',
        f'-DPF_QUIET_VAL={quiet}', f'-DPF_DISTANCE_VAL={dist}', f'-DPF_MAX_OUT_VAL={maxout}',
        f'-DPF_MSHR_DEPTH_VAL={mshr}', f'-DPF_MSHR_RESERVE_VAL={res}', f'-DMEM_LAT_VAL={memlat}',
        '-DG6LC_MUT_PF_NO_REDUNDANT_REARM', *extra_defs,
        f'-I{tp / "common_cells/include"}', f'-I{tp / "axi/include"}', *[str(s) for s in srcs],
        '--top-module', 'tb_g6lc_l3_pf_pipe_hyp8', '--Mdir', str(mdir), '-o', 'tb']
    r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=240)
    if r.returncode != 0:
        print((r.stdout + r.stderr)[-3000:])
        raise RuntimeError(f'build {name} failed rc={r.returncode}')
    return mdir / 'tb'

configs = [
    ('m4r1', [], 8, 8, 4, 1),
    ('m4r0', [], 8, 8, 4, 0),
    ('m8r1', [], 8, 8, 8, 1),
    ('m8r5', [], 8, 8, 8, 5),
]
for label, defs, dist, maxout, mshr, res in configs:
    exe = build(label, defs, dist=dist, maxout=maxout, mshr=mshr, res=res)
    for spacing in (0,2,8):
        p = subprocess.run([str(exe), f'+pf_spacing={spacing}'], capture_output=True, text=True, timeout=60)
        text = p.stdout + p.stderr
        line = next((x for x in text.splitlines() if 'L3PF_SPACING_RES' in x), text.strip()[-240:])
        print(f'{label:8s} ' + line + f' rc={p.returncode}', flush=True)
print('L3PF_RESERVE_ISO_DONE')
