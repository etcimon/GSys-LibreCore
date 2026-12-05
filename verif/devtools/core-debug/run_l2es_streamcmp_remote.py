#!/usr/bin/env python3
import os, subprocess
from pathlib import Path

data=Path(os.environ['TH_DATA_DIR']); out=Path(os.environ['TH_OUT_DIR'])
vlt_dir=Path(os.environ.get('HYP8_VERILATOR_DIR','/opt/testharness/src/verilator-g6lc-clkskip'))
vlt=str(vlt_dir/'bin/verilator')
env=dict(os.environ,VERILATOR_ROOT=str(vlt_dir),VPATH=str(vlt_dir/'include'))
root=data/'coh-l2-escompare'; hyp=root/'hyp_apu'; tp=root/'tp'; tb=root/'tb'
common=[tp/'axi/src/axi_pkg.sv',tp/'tech_cells_generic/src/rtl/tc_sram.sv',
 hyp/'l2_cache/g6lc_l2_pkg.sv',hyp/'l2_cache/g6lc_l2_tag.sv',hyp/'l2_cache/g6lc_l2_data.sv',
 hyp/'l2_cache/g6lc_l2_mshr.sv',hyp/'l2_cache/g6lc_l2_wtrk.sv',hyp/'l2_cache/g6lc_l2_pf.sv']
for label,top in [('esbase','g6lc_l2_top_es.sv'),('esstream','g6lc_l2_top_esstream.sv')]:
    srcs=common+[hyp/'l2_cache'/top,tb/'tb_g6lc_l2.sv']
    mdir=out/('obj_'+label)
    cmd=[vlt,'--binary','--timing','--assert','-j','2','-Wno-fatal','-Wno-TIMESCALEMOD','-Wno-UNUSED',
     '-Wno-WIDTHTRUNC','-Wno-WIDTHEXPAND','-Wno-PINCONNECTEMPTY','-Wno-CASEINCOMPLETE','-Wno-UNOPTFLAT',
     '-Wno-DECLFILENAME','-Wno-BLKSEQ','-Wno-SYNCASYNCNET','-Wno-VARHIDDEN',
     '-GPOSTED_WRITES=1','-I'+str(tp/'common_cells/include'),*[str(s) for s in srcs],'--top-module','tb_g6lc_l2',
     '--Mdir',str(mdir),'-o','tb_l2es']
    r=subprocess.run(cmd,env=env,capture_output=True,text=True,timeout=600)
    print(label,'build rc',r.returncode,(r.stdout+r.stderr)[-800:])
    if r.returncode: raise SystemExit(f'{label} build failed rc={r.returncode}')
    exe=mdir/'tb_l2es'
    p=subprocess.run([str(exe),'+early-serve'],capture_output=True,text=True,timeout=60)
    text=p.stdout+p.stderr
    print(label,'run rc',p.returncode)
    for line in text.splitlines():
        if '[L2ES]' in line or 'L2ES_' in line: print(label,line)
    if p.returncode!=0 or '[L2ES] RESULT pass' not in text:
        raise SystemExit(f'{label} failed')
print('L2ES_STREAM_COMPARE_DONE')
