import sys,shutil,subprocess,tarfile,os
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
base=Path('.devin-tmp/coh-l2-hitmax-frontsys')
root=Path('.devin-tmp/coh-l2-latestcmp')
if root.exists(): shutil.rmtree(root)
shutil.copytree(base,root)
l2=root/'hyp_apu/l2_cache'
shutil.copyfile('.devin-tmp/g6lc_l2_top.earlyserve_clean.sv',l2/'g6lc_l2_top_clean.sv')
shutil.copyfile('.devin-tmp/g6lc_l2_top.earlyserve_latest.sv',l2/'g6lc_l2_top_latest.sv')
runner=root/'run_latestcmp.py'
runner.write_text(r'''#!/usr/bin/env python3
import os,subprocess
from pathlib import Path
root=Path('/opt/testharness/runs/leaf-latestcmp/data/coh-l2-latestcmp')
out=Path('/opt/testharness/runs/leaf-latestcmp/output')
out.mkdir(parents=True,exist_ok=True)
vlt_dir=Path('/opt/testharness/src/verilator-g6lc-clkskip')
vlt=str(vlt_dir/'bin/verilator')
env=dict(os.environ,VERILATOR_ROOT=str(vlt_dir),VPATH=str(vlt_dir/'include'))
hyp=root/'hyp_apu';tp=root/'tp';tb=root/'tb'
common=[tp/'common_cells/src/cf_math_pkg.sv',tp/'axi/src/axi_pkg.sv',tp/'tech_cells_generic/src/rtl/tc_sram.sv',hyp/'l2_cache/g6lc_l2_pkg.sv',hyp/'l3_cache/g6lc_l3_pkg.sv',hyp/'l2_cache/g6lc_l2_tag.sv',hyp/'l2_cache/g6lc_l2_data.sv',hyp/'l2_cache/g6lc_l2_mshr.sv',hyp/'l2_cache/g6lc_l2_pf.sv',hyp/'l2_cache/g6lc_l2_wtrk.sv']

def build(label):
 mdir=out/('obj_'+label)
 top=hyp/'l2_cache'/f'g6lc_l2_top_{label}.sv'
 srcs=common+[top,hyp/'l3_cache/g6lc_l3_top.sv',tb/'tb_g6lc_l3_pf_pipe_hyp8.sv']
 cmd=[vlt,'--cc','--main','--exe','--build','-j','2','--timing','--assert','-CFLAGS','-O0','-Wno-fatal','-Wno-TIMESCALEMOD','-Wno-UNUSED','-Wno-WIDTHTRUNC','-Wno-WIDTHEXPAND','-Wno-PINCONNECTEMPTY','-Wno-CASEINCOMPLETE','-Wno-UNOPTFLAT','-Wno-DECLFILENAME','-Werror-LATCH','-DPF_QUIET_VAL=0','-DPF_DISTANCE_VAL=8','-DPF_MAX_OUT_VAL=8','-DPF_MSHR_DEPTH_VAL=4','-DPF_MSHR_RESERVE_VAL=1','-DMEM_LAT_VAL=4','-I'+str(tp/'common_cells/include'),'-I'+str(tp/'axi/include'),*[str(s) for s in srcs],'--top-module','tb_g6lc_l3_pf_pipe_hyp8','--Mdir',str(mdir),'-o','tb']
 r=subprocess.run(cmd,env=env,capture_output=True,text=True,timeout=240)
 print('BUILD',label,'rc',r.returncode,flush=True)
 if r.returncode:
  print((r.stdout+r.stderr)[-4000:],flush=True); return None
 return mdir/'tb'
for label in ['clean','latest']:
 exe=build(label)
 if not exe: continue
 for spacing in (0,2,8):
  p=subprocess.run([str(exe),f'+pf_spacing={spacing}'],capture_output=True,text=True,timeout=60)
  text=p.stdout+p.stderr
  line=next((x for x in text.splitlines() if 'L3PF_SPACING_RES' in x),text.strip()[-300:])
  print(f'RES {label} spacing{spacing} {line} rc={p.returncode}',flush=True)
print('LATESTCMP_DONE',flush=True)
''')
tar=Path('.devin-tmp/coh-l2-latestcmp.tar.gz')
if tar.exists(): tar.unlink()
with tarfile.open(tar,'w:gz') as tf: tf.add(root,arcname='coh-l2-latestcmp')
print('tar',tar.stat().st_size)
r=th.Remote(th.HOST);r.start_master()
try:
 rd='/opt/testharness/runs/leaf-latestcmp'
 r.run(f'mkdir -p {rd}/data {rd}/output',check=False,capture=True,timeout=10)
 r.push(tar,f'{rd}/coh-l2-latestcmp.tar.gz')
 st=r.run(f'cd {rd}/data && tar xzf {rd}/coh-l2-latestcmp.tar.gz && chmod +x {rd}/data/coh-l2-latestcmp/run_latestcmp.py && cd {rd} && setsid python3 -u {rd}/data/coh-l2-latestcmp/run_latestcmp.py > {rd}/output/leaf.log 2>&1 < /dev/null & echo LEAFCMP_LAUNCHED',check=False,capture=True,timeout=20)
 print(st.stdout,st.stderr)
finally:r.close()
