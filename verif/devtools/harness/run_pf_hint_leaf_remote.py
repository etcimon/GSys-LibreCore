#!/usr/bin/env python3
import os, subprocess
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
    hyp_apu / 'l3_cache/g6lc_l3_top.sv', tb_dir / 'tb_g6lc_pf_hint_hyp8.sv',
]
mdir = out / 'obj'
cmd = [vlt, '--cc', '--main', '--exe', '--build', '-j', '4', '--timing', '--assert',
       '-CFLAGS', '-O0', '-Wno-fatal', '-Wno-TIMESCALEMOD', '-Wno-UNUSED',
       '-Wno-WIDTHTRUNC', '-Wno-WIDTHEXPAND', '-Wno-PINCONNECTEMPTY',
       '-Wno-CASEINCOMPLETE', '-Wno-UNOPTFLAT', '-Wno-DECLFILENAME', '-Werror-LATCH',
       f'-I{tp / "common_cells/include"}', f'-I{tp / "axi/include"}',
       *[str(s) for s in srcs], '--top-module', 'tb_g6lc_pf_hint_hyp8',
       '--Mdir', str(mdir), '-o', 'tb']
r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=180)
if r.returncode != 0:
    print((r.stdout + r.stderr)[-3000:])
    raise SystemExit(r.returncode)
p = subprocess.run([str(mdir / 'tb')], capture_output=True, text=True, timeout=60)
print(p.stdout + p.stderr)
assert p.returncode == 0 and 'PASS tb_g6lc_pf_hint_hyp8' in p.stdout
print('PF_HINT_LEAF_PASS')
