#!/usr/bin/env python3
import os,subprocess
from pathlib import Path
data=Path(os.environ['TH_DATA_DIR']);out=Path(os.environ['TH_OUT_DIR'])
vlt_dir=Path(os.environ.get('HYP8_VERILATOR_DIR','/opt/testharness/src/verilator-g6lc-clkskip'))
vlt=str(vlt_dir/'bin/verilator')
env=dict(os.environ,VERILATOR_ROOT=str(vlt_dir),VPATH=str(vlt_dir/'include'))
root=data/'coh-l2-bitmask';hyp=root/'hyp_apu';tp=root/'tp';tb=root/'tb'
srcs=[tp/'common_cells/src/cf_math_pkg.sv',tp/'axi/src/axi_pkg.sv',tp/'tech_cells_generic/src/rtl/tc_sram.sv',hyp/'l2_cache/g6lc_l2_pkg.sv',hyp/'l3_cache/g6lc_l3_pkg.sv',hyp/'l2_cache/g6lc_l2_tag.sv',hyp/'l2_cache/g6lc_l2_data.sv',hyp/'l2_cache/g6lc_l2_mshr.sv',hyp/'l2_cache/g6lc_l2_pf.sv',hyp/'l2_cache/g6lc_l2_wtrk.sv',hyp/'l2_cache/g6lc_l2_top.sv',hyp/'l3_cache/g6lc_l3_top.sv',tb/'tb_g6lc_l3_pf_pipe_hyp8.sv']
cmd=[vlt,'--lint-only','--timing','--assert','-Wno-fatal','-Wno-TIMESCALEMOD','-Wno-UNUSED','-Wno-WIDTHTRUNC','-Wno-WIDTHEXPAND','-Wno-PINCONNECTEMPTY','-Wno-CASEINCOMPLETE','-Wno-UNOPTFLAT','-Wno-DECLFILENAME','-Werror-LATCH','-DPF_QUIET_VAL=0','-DPF_DISTANCE_VAL=8','-DPF_MAX_OUT_VAL=8','-DPF_MSHR_DEPTH_VAL=4','-DPF_MSHR_RESERVE_VAL=1','-DMEM_LAT_VAL=4','-I'+str(tp/'common_cells/include'),'-I'+str(tp/'axi/include'),*[str(s) for s in srcs],'--top-module','tb_g6lc_l3_pf_pipe_hyp8']
r=subprocess.run(cmd,env=env,capture_output=True,text=True,timeout=120)
print('BITMASK_LINT rc',r.returncode)
print((r.stdout+r.stderr)[-4000:])
