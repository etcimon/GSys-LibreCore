#!/usr/bin/env python3
"""Remote retry-RTL L3 prefetch geometry sweep (corrected-handshake xpage leaf)."""
import os
import subprocess
from pathlib import Path

data = Path(os.environ['TH_DATA_DIR'])
out = Path(os.environ['TH_OUT_DIR'])
vlt_dir = Path(os.environ.get('HYP8_VERILATOR_DIR', '/opt/testharness/src/verilator-g6lc-clkskip'))
vlt = str(vlt_dir / 'bin/verilator')
env = dict(os.environ, VERILATOR_ROOT=str(vlt_dir), VPATH=str(vlt_dir / 'include'))
hyp_apu = data / 'coh-l2-retry' / 'hyp_apu'
tp = data / 'coh-l2-retry' / 'tp'
tb_dir = data / 'coh-l2-retry' / 'tb'
srcs = [
    tp / 'common_cells/src/cf_math_pkg.sv', tp / 'axi/src/axi_pkg.sv',
    tp / 'tech_cells_generic/src/rtl/tc_sram.sv',
    hyp_apu / 'l2_cache/g6lc_l2_pkg.sv', hyp_apu / 'l3_cache/g6lc_l3_pkg.sv',
    hyp_apu / 'l2_cache/g6lc_l2_tag.sv', hyp_apu / 'l2_cache/g6lc_l2_data.sv',
    hyp_apu / 'l2_cache/g6lc_l2_mshr.sv', hyp_apu / 'l2_cache/g6lc_l2_pf.sv',
    hyp_apu / 'l2_cache/g6lc_l2_wtrk.sv', hyp_apu / 'l2_cache/g6lc_l2_top.sv',
    hyp_apu / 'l3_cache/g6lc_l3_top.sv', tb_dir / 'tb_g6lc_l3_pf_xpage_hyp8.sv',
]

def build(dist, maxout, mshr):
    name = f'd{dist}o{maxout}m{mshr}'
    mdir = out / name
    cmd = [vlt, '--cc', '--main', '--exe', '--build', '-j', '4', '--timing', '--assert',
        '-CFLAGS', '-O0', '-Wno-fatal', '-Wno-TIMESCALEMOD', '-Wno-UNUSED', '-Wno-WIDTHTRUNC',
        '-Wno-WIDTHEXPAND', '-Wno-PINCONNECTEMPTY', '-Wno-CASEINCOMPLETE', '-Wno-UNOPTFLAT',
        '-Wno-DECLFILENAME', '-Werror-LATCH', '-DPF_QUIET_VAL=2',
        f'-DPF_DISTANCE_VAL={dist}', f'-DPF_MAX_OUT_VAL={maxout}',
        f'-DPF_MSHR_DEPTH_VAL={mshr}', '-DPF_MSHR_RESERVE_VAL=1',
        f'-I{tp / "common_cells/include"}', f'-I{tp / "axi/include"}', *[str(s) for s in srcs],
        '--top-module', 'tb_g6lc_l3_pf_xpage_hyp8', '--Mdir', str(mdir), '-o', 'tb']
    r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=180)
    if r.returncode != 0:
        print((r.stdout + r.stderr)[-2500:])
        raise RuntimeError(f'build {name} failed rc={r.returncode}')
    return mdir / 'tb'

for dist, maxout, mshr in ((4,4,4),(4,4,6),(4,4,8),(6,6,6),(8,8,8)):
    exe = build(dist, maxout, mshr)
    for spacing in (0,2,8):
        p = subprocess.run([str(exe), f'+pf_spacing={spacing}'], capture_output=True, text=True, timeout=60)
        text = p.stdout + p.stderr
        line = next((x for x in text.splitlines() if 'L3PF_SPACING_RES' in x), text.strip()[-240:])
        print(f'GEOM d{dist}o{maxout}m{mshr} {line} rc={p.returncode}')
print('L3PF_RETRY_GEOMETRY_SWEEP_DONE')
