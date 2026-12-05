#!/usr/bin/env python3
"""Remote isolated runner for hyp8 g6lc_coherence_hub (scenarios 0..28 + mutant + L2 stack)."""
import os
import re
import subprocess
from pathlib import Path

data = Path(os.environ['TH_DATA_DIR'])
out = Path(os.environ['TH_OUT_DIR'])
root = next(data.glob('*'))
vlt_dir = Path(os.environ.get('HYP8_VERILATOR_DIR', '/opt/testharness/src/verilator-g6lc-clkskip'))
vlt = str(vlt_dir / 'bin/verilator')
env = dict(os.environ, VERILATOR_ROOT=str(vlt_dir), VPATH=str(vlt_dir / 'include'))

# Extract g6lc_l2_tb_pkg from tb_g6lc_l2.sv
l2_tb_text = (root / 'verif/tb/l2/tb_g6lc_l2.sv').read_text()
m = re.search(r'(?ms)^package g6lc_l2_tb_pkg;.*?^endpackage', l2_tb_text)
assert m, 'g6lc_l2_tb_pkg not found'
types_sv = out / 'types.sv'
types_sv.write_text(m.group(0) + '\n')

R = root / 'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu'
srcs = [
    types_sv,
    root / 'core/include/config_pkg.sv',
    root / 'core/include/cva6_config_pkg.sv',
    root / 'core/include/riscv_pkg.sv',
    root / 'core/include/ariane_pkg.sv',
    root / 'core/include/g6lc_pkg.sv',
    root / 'vendor/pulp-platform/axi/src/axi_pkg.sv',
    root / 'vendor/pulp-platform/axi/src/axi_cut.sv',
    root / 'vendor/pulp-platform/common_cells/src/spill_register.sv',
    root / 'vendor/pulp-platform/common_cells/src/spill_register_flushable.sv',
    root / 'vendor/pulp-platform/tech_cells_generic/src/rtl/tc_sram.sv',
    root / 'vendor/pulp-platform/tech_cells_generic/src/rtl/tc_clk.sv',
    R / 'coherence/g6lc_coherence_pkg.sv',
    R / 'coherence/g6lc_inval_bus.sv',
    R / 'coherence/g6lc_snoop_filter.sv',
    R / 'coherence/g6lc_ooo_snoop_filter.sv',
    R / 'coherence/g6lc_lr_sc_tracker.sv',
    R / 'coherence/g6lc_l1_inv_adapter.sv',
    R / 'coherence/g6lc_coherence_hub.sv',
    R / 'coherence/g6lc_cmo_engine.sv',
    R / 'l2_cache/g6lc_l2_pkg.sv',
    R / 'l2_cache/g6lc_l2_tag.sv',
    R / 'l2_cache/g6lc_l2_data.sv',
    R / 'l2_cache/g6lc_l2_mshr.sv',
    R / 'l2_cache/g6lc_l2_wtrk.sv',
    R / 'l2_cache/g6lc_l2_pf.sv',
    R / 'l2_cache/g6lc_l2_top.sv',
    R / 'l3_cache/g6lc_l3_pkg.sv',
    R / 'l3_cache/g6lc_l3_inclusive_inv.sv',
    R / 'l3_cache/g6lc_server_prefetcher.sv',
    R / 'l3_cache/g6lc_l3_top.sv',
    root / 'verif/tb/l2/tb_g6lc_coherence_hub.sv',
]

def build(name, top, extra=()):
    mdir = out / name
    cmd = [
        vlt, '--cc', '--main', '--exe', '--build', '-j', '2', '--timing',
        '-Wno-fatal', '-Wno-DECLFILENAME', '-Wno-WIDTHEXPAND', '-Wno-WIDTHTRUNC',
        '-Wno-UNUSED', '-Wno-PINCONNECTEMPTY',
        f'-I{root / "core/include"}', f'-I{root / "corev_apu/include"}',
        f'-I{root / "vendor/pulp-platform/axi/include"}',
        *extra, *[str(s) for s in srcs],
        '--top-module', top, '--Mdir', str(mdir), '-o', name,
    ]
    r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=180)
    (out / f'{name}.build.log').write_text(r.stdout + r.stderr)
    if r.returncode != 0:
        print((r.stdout + r.stderr)[-3000:])
        raise RuntimeError(f'build {name} failed rc={r.returncode}')
    return mdir / name

# 1. Hub OOO=0 (broadcast): scenarios 0..6, 8..11, 13..15, 17..19, 21..25, 27..29
# (7 needs OT=1; 12/26 need OOO=1 NC=3; 16/20 assert lowest-slot AW order whereas hyp8 A106 uses high-slot AW)
hub_bc = build('hub_bc', 'tb_g6lc_coherence_hub', ['-GOOO=0'])
for s in [i for i in range(30) if i not in (7, 12, 16, 20, 26)]:
    r = subprocess.run([str(hub_bc), f'+scenario={s}'], capture_output=True, text=True, timeout=60)
    txt = r.stdout + r.stderr
    if r.returncode != 0 or f'HUB_PASS scenario={s}' not in txt:
        print(f'FAIL hub_bc scenario={s}:\n{txt[-1000:]}')
        raise RuntimeError(f'hub_bc scenario={s} failed')
print('HUB_BC_PASS count=25')

# 2. Hub OOO=1 (COH_OOO snoop filter, 3-core): scenarios 0, 1, 3, 8, 12, 26, 28, 29
hub_ooo = build('hub_ooo', 'tb_g6lc_coherence_hub', ['-GOOO=1', '-GNC=3'])
for s in [0, 1, 3, 8, 12, 26, 28, 29]:
    r = subprocess.run([str(hub_ooo), f'+scenario={s}'], capture_output=True, text=True, timeout=60)
    txt = r.stdout + r.stderr
    if r.returncode != 0 or f'HUB_PASS scenario={s}' not in txt:
        print(f'FAIL hub_ooo scenario={s}:\n{txt[-1000:]}')
        raise RuntimeError(f'hub_ooo scenario={s} failed')
    if s in (12, 28):
        print(f'hub_ooo s={s}:', ' | '.join(ln.strip() for ln in txt.splitlines() if 'HUB_' in ln))
print('HUB_OOO_PASS')

# 3a. Mutant G6LC_MUT_HUB_SIG_WAIT_WBUSY on scenario 28 (must fail HUB_B2B_OVERLAP_CYCLES)
hub_mut = build('hub_mut', 'tb_g6lc_coherence_hub', ['-GOOO=1', '-GNC=3', '-DG6LC_MUT_HUB_SIG_WAIT_WBUSY'])
rm = subprocess.run([str(hub_mut), '+scenario=28'], capture_output=True, text=True, timeout=60)
mtxt = rm.stdout + rm.stderr
print('HUB_MUT_WBUSY_28:', ' | '.join(ln.strip() for ln in mtxt.splitlines() if 'HUB_' in ln or 'Fatal' in ln or 'Error' in ln))
assert rm.returncode != 0 and 'HUB_B2B_OVERLAP_CYCLES' in mtxt, 'wbusy mutant not caught'

# 3b. Mutant G6LC_MUT_HUB_NO_INV_OWED on scenario 12 (must fail HUB_B_BEFORE_INVAL)
hub_mut2 = build('hub_mut_inv', 'tb_g6lc_coherence_hub', ['-GOOO=1', '-GNC=3', '-DG6LC_MUT_HUB_NO_INV_OWED'])
rm2 = subprocess.run([str(hub_mut2), '+scenario=12'], capture_output=True, text=True, timeout=60)
mtxt2 = rm2.stdout + rm2.stderr
print('HUB_MUT_INV_12:', ' | '.join(ln.strip() for ln in mtxt2.splitlines() if 'HUB_' in ln or 'Fatal' in ln or 'Error' in ln))
assert rm2.returncode != 0 and 'HUB_B_BEFORE_INVAL' in mtxt2, 'inv_owed mutant not caught'

# 3c. Mutant G6LC_MUT_HUB_SINGLE_W_OWNER on scenario 29 (must fail HUB_WFIFO_AW_OVERLAP)
hub_mut3 = build('hub_mut_wfifo', 'tb_g6lc_coherence_hub', ['-GOOO=1', '-GNC=3', '-DG6LC_MUT_HUB_SINGLE_W_OWNER'])
rm3 = subprocess.run([str(hub_mut3), '+scenario=29'], capture_output=True, text=True, timeout=60)
mtxt3 = rm3.stdout + rm3.stderr
print('HUB_MUT_WFIFO_29:', ' | '.join(ln.strip() for ln in mtxt3.splitlines() if 'HUB_' in ln or 'Fatal' in ln or 'Error' in ln))
assert rm3.returncode != 0 and 'HUB_WFIFO_AW_OVERLAP' in mtxt3, 'single-W-owner mutant not caught'

# 4. Coherence + L2 stack (tb_g6lc_coherence_l2, COH_OOO, scenarios 0..7)
coh_l2 = build('coh_l2', 'tb_g6lc_coherence_l2', ['-GUSE_L3=0'])
for s in range(8):
    r = subprocess.run([str(coh_l2), f'+scenario={s}'], capture_output=True, text=True, timeout=60)
    txt = r.stdout + r.stderr
    if r.returncode != 0 or f'COH_L2_PASS scenario={s}' not in txt:
        print(f'FAIL coh_l2 scenario={s}:\n{txt[-1000:]}')
        raise RuntimeError(f'coh_l2 scenario={s} failed')
print('COH_L2_0_7_PASS')

# 5. Coherence + L2 + L3 stack (USE_L3=1, scenarios 0..7)
coh_l3 = build('coh_l3', 'tb_g6lc_coherence_l2', ['-GUSE_L3=1'])
for s in range(8):
    r = subprocess.run([str(coh_l3), f'+scenario={s}'], capture_output=True, text=True, timeout=60)
    txt = r.stdout + r.stderr
    if r.returncode != 0 or f'COH_L2_PASS scenario={s}' not in txt:
        print(f'FAIL coh_l3 scenario={s}:\n{txt[-1000:]}')
        raise RuntimeError(f'coh_l3 scenario={s} failed')
print('COH_L3_0_7_PASS')
print('COH_HUB_OVERLAP_REMOTE_PASS')
