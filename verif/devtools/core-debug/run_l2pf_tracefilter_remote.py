#!/usr/bin/env python3
"""Remote positive+negative L2 prefetch leaf against the current hyp8 retry/quiet RTL."""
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
cmd = [vlt, '--binary', '--timing', '--assert', '-j', '4', '-Wno-fatal',
       '-Wno-TIMESCALEMOD', '-Wno-UNUSED', '-Wno-WIDTHTRUNC', '-Wno-WIDTHEXPAND',
       '-Wno-PINCONNECTEMPTY', '-Wno-CASEINCOMPLETE', '-Wno-UNOPTFLAT',
       '-Wno-DECLFILENAME', '-Wno-BLKSEQ', '-Wno-SYNCASYNCNET', '-Wno-VARHIDDEN',
       '-DL2TB_STATIC', '-DL2PF_TRACE', '-I' + str(tp / 'common_cells/include'),
       *[str(s) for s in srcs], '--top-module', 'tb_g6lc_l2_pf',
       '--Mdir', str(out / 'obj'), '-o', 'tb_l2pf']
r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=180)
print((r.stdout + r.stderr)[-3000:])
if r.returncode != 0:
    raise SystemExit(f'build failed rc={r.returncode}')
exe = out / 'obj' / 'tb_l2pf'
for label, extra in (('POS', []), ('NEG', ['+oracle_negative'])):
    p = subprocess.run([str(exe), *extra], capture_output=True, text=True, timeout=60)
    text = p.stdout + p.stderr
    print(f'L2PF_{label}_RC {p.returncode}')
    print('
'.join([ln for ln in text.splitlines() if (('PF_DROP' in ln) or ('PF_ISSUE' in ln) or ('PF_PROBE' in ln) or ('FULLSET' in ln))][-160:]))
    if label == 'POS':
        assert p.returncode == 0 and 'RTL_REVIEW_PASS l2_pf' in text, 'positive failed'
    else:
        assert p.returncode != 0 or 'L2PF_' in text or '%Fatal' in text, 'negative control did not fire'
