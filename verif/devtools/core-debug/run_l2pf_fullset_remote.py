#!/usr/bin/env python3
"""Remote full-set suppression leaf: positive plus no-suppression mutant."""
import os
import subprocess
from pathlib import Path

data = Path(os.environ['TH_DATA_DIR'])
out = Path(os.environ['TH_OUT_DIR'])
vlt_dir = Path(os.environ.get('HYP8_VERILATOR_DIR', '/opt/testharness/src/verilator-g6lc-clkskip'))
vlt = str(vlt_dir / 'bin/verilator')
env = dict(os.environ, VERILATOR_ROOT=str(vlt_dir), VPATH=str(vlt_dir / 'include'))
hyp = data / 'coh-l2-retry' / 'hyp_apu'
tp = data / 'coh-l2-retry' / 'tp'
tb = data / 'coh-l2-retry' / 'tb'
srcs = [
    tp / 'axi/src/axi_pkg.sv',
    tp / 'tech_cells_generic/src/rtl/tc_sram.sv',
    hyp / 'l2_cache/g6lc_l2_pkg.sv', hyp / 'l2_cache/g6lc_l2_tag.sv',
    hyp / 'l2_cache/g6lc_l2_data.sv', hyp / 'l2_cache/g6lc_l2_mshr.sv',
    hyp / 'l2_cache/g6lc_l2_wtrk.sv', hyp / 'l2_cache/g6lc_l2_pf.sv',
    hyp / 'l2_cache/g6lc_l2_top.sv', tb / 'tb_g6lc_l2.sv',
    tb / 'tb_g6lc_l2_pf.sv',
]

def build(name, extra=()):
    cmd = [vlt, '--binary', '--timing', '--assert', '-j', '4', '-Wno-fatal',
           '-Wno-TIMESCALEMOD', '-Wno-UNUSED', '-Wno-WIDTHTRUNC', '-Wno-WIDTHEXPAND',
           '-Wno-PINCONNECTEMPTY', '-Wno-CASEINCOMPLETE', '-Wno-UNOPTFLAT',
           '-Wno-DECLFILENAME', '-Wno-BLKSEQ', '-Wno-SYNCASYNCNET', '-Wno-VARHIDDEN',
           '-DL2TB_STATIC', '-I' + str(tp / 'common_cells/include'),
           *[str(s) for s in srcs], '--top-module', 'tb_g6lc_l2_pf',
           '--Mdir', str(out / name), '-o', 'tb_l2pf', *extra]
    r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=180)
    if r.returncode != 0:
        print((r.stdout + r.stderr)[-2500:])
        raise SystemExit(f'build {name} failed rc={r.returncode}')
    return out / name / 'tb_l2pf'

pos = build('obj_pos')
p = subprocess.run([str(pos)], capture_output=True, text=True, timeout=60)
text = p.stdout + p.stderr
print('POS_RC', p.returncode)
print('\n'.join(text.splitlines()[-12:]))
assert p.returncode == 0 and 'RTL_REVIEW_PASS l2_pf' in text and 'fullskip=3' in text, 'positive fullset leaf failed'

mut = build('obj_mut_nofullset', ['-DG6LC_MUT_PF_NO_FULLSET_SUPPRESS'])
m = subprocess.run([str(mut)], capture_output=True, text=True, timeout=60)
mtxt = m.stdout + m.stderr
print('MUT_RC', m.returncode)
print('\n'.join(mtxt.splitlines()[-12:]))
assert m.returncode != 0 and 'L2PF_NO_FULLSET_SKIP' in mtxt, 'no-fullset mutation not caught'
print('L2PF_FULLSET_LEAF_PASS')
