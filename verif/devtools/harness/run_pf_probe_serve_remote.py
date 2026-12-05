#!/usr/bin/env python3
"""Remote leaf A/B for retiring prefetch probes during fill-serve states."""
import os
import subprocess
from pathlib import Path

data = Path(os.environ['TH_DATA_DIR'])
out = Path(os.environ['TH_OUT_DIR'])
vlt_dir = Path(os.environ.get('HYP8_VERILATOR_DIR', '/opt/testharness/src/verilator-g6lc-clkskip'))
vlt = str(vlt_dir / 'bin/verilator')
env = dict(os.environ, VERILATOR_ROOT=str(vlt_dir), VPATH=str(vlt_dir / 'include'))
root = data / 'coh-l2-hitmax-pfserve'
hyp_apu = root / 'hyp_apu'; tp = root / 'tp'; tb_dir = root / 'tb'
srcs = [
    tp/'common_cells/src/cf_math_pkg.sv', tp/'axi/src/axi_pkg.sv', tp/'tech_cells_generic/src/rtl/tc_sram.sv',
    hyp_apu/'l2_cache/g6lc_l2_pkg.sv', hyp_apu/'l3_cache/g6lc_l3_pkg.sv', hyp_apu/'l2_cache/g6lc_l2_tag.sv',
    hyp_apu/'l2_cache/g6lc_l2_data.sv', hyp_apu/'l2_cache/g6lc_l2_mshr.sv', hyp_apu/'l2_cache/g6lc_l2_pf.sv',
    hyp_apu/'l2_cache/g6lc_l2_wtrk.sv', hyp_apu/'l2_cache/g6lc_l2_top.sv', hyp_apu/'l3_cache/g6lc_l3_top.sv',
    tb_dir/'tb_g6lc_l3_pf_pipe_hyp8.sv']

def build(label, extra):
 mdir=out/label
 cmd=[vlt,'--cc','--main','--exe','--build','-j','2','--timing','--assert','-CFLAGS','-O0','-Wno-fatal','-Wno-TIMESCALEMOD','-Wno-UNUSED','-Wno-WIDTHTRUNC','-Wno-WIDTHEXPAND','-Wno-PINCONNECTEMPTY','-Wno-CASEINCOMPLETE','-Wno-UNOPTFLAT','-Wno-DECLFILENAME','-Werror-LATCH','-DPF_QUIET_VAL=0','-DPF_DISTANCE_VAL=8','-DPF_MAX_OUT_VAL=8','-DPF_MSHR_DEPTH_VAL=4','-DPF_MSHR_RESERVE_VAL=1','-DMEM_LAT_VAL=4','-DG6LC_MUT_PF_NO_REDUNDANT_REARM',*extra,f'-I{tp/"common_cells/include"}',f'-I{tp/"axi/include"}',*[str(s) for s in srcs],'--top-module','tb_g6lc_l3_pf_pipe_hyp8','--Mdir',str(mdir),'-o','tb']
 r=subprocess.run(cmd,env=env,capture_output=True,text=True,timeout=240)
 if r.returncode:
  print((r.stdout+r.stderr)[-2500:]); raise RuntimeError(label)
 return mdir/'tb'
for label,extra in [('idleonly',[]),('probeserve',['-DG6LC_MUT_PF_PROBE_SERVE'])]:
 exe=build(label,extra)
 for spacing in (0,2,8):
  p=subprocess.run([str(exe),f'+pf_spacing={spacing}'],capture_output=True,text=True,timeout=60)
  text=p.stdout+p.stderr
  line=next((x for x in text.splitlines() if 'L3PF_SPACING_RES' in x),text.strip()[-220:])
  print(f'{label:10s} '+line+f' rc={p.returncode}',flush=True)
print('L3PF_PROBE_SERVE_DONE')
