#!/usr/bin/env python3
"""Remote runner for tb_g6lc_mmu_noncanon_hyp8 (positive + 2 mutations)."""
import os
import subprocess
from pathlib import Path

data = Path(os.environ['TH_DATA_DIR'])
out = Path(os.environ['TH_OUT_DIR'])
roots = [m.parent for m in data.rglob('manifest.json')]
assert len(roots) == 1, f'expected 1 manifest, got {roots}'
root = roots[0]
hyp = root / 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core'
vlt_dir = Path(os.environ.get('HYP8_VERILATOR_DIR', '/opt/testharness/src/verilator-g6lc-clkskip'))
vlt = str(vlt_dir / 'bin/verilator')
env = dict(os.environ, VERILATOR_ROOT=str(vlt_dir), VPATH=str(vlt_dir / 'include'))

tp = root / 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/third_party/vendor/pulp-platform'
srcs = [
    tp / 'common_cells/src/cf_math_pkg.sv',
    hyp / 'hyp_cells/g6lc_hyp_lzc.sv',
    hyp / 'hyp_cells/g6lc_hyp_lfsr.sv',
    hyp / 'include/config_pkg.sv',
    hyp / 'include/build_config_pkg.sv',
    hyp / 'include/g6lc_hyp_pkg.sv',
    hyp / 'include/g6lc64_hyp8_mc_config_pkg.sv',
    hyp / 'include/riscv_pkg.sv',
    hyp / 'include/g6lc_core_pkg.sv',
    hyp / 'pmp/src/pmp_entry.sv',
    hyp / 'pmp/src/pmp.sv',
    hyp / 'pmp/src/pmp_data_if.sv',
    hyp / 'g6lc_mmu/g6lc_tlb.sv',
    hyp / 'g6lc_mmu/g6lc_shared_tlb.sv',
    hyp / 'g6lc_mmu/g6lc_tlb_miss_router.sv',
    hyp / 'g6lc_mmu/g6lc_ptw.sv',
    hyp / 'g6lc_mmu/g6lc_mmu.sv',
    root / 'verif/tb/core/tb_g6lc_mmu_noncanon_hyp8.sv',
]

def build(name, extra=()):
    mdir = out / name
    cmd = [
        vlt, '--cc', '--main', '--exe', '--build', '-j', '2', '--timing', '--assert',
        '-Wno-fatal', '-Wno-TIMESCALEMOD', '-Wno-UNUSED', '-Wno-WIDTHTRUNC',
        '-Wno-WIDTHEXPAND', '-Wno-PINCONNECTEMPTY', '-Wno-CASEINCOMPLETE',
        '-Wno-UNOPTFLAT', '-Wno-DECLFILENAME', '-Werror-LATCH', '-DG6LC_FETCH_B',
        f'-I{hyp / "include"}', f'-I{hyp / "ooo"}',
        *[str(s) for s in srcs],
        '--top-module', 'tb_g6lc_mmu_noncanon_hyp8',
        '--Mdir', str(mdir), '-o', 'tb', *extra,
    ]
    r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=180)
    (out / f'{name}.build.log').write_text(r.stdout + r.stderr)
    if r.returncode != 0:
        print((r.stdout + r.stderr)[-3000:])
        raise RuntimeError(f'build {name} failed rc={r.returncode}')
    return mdir / 'tb'

pos_bin = build('pos')
p = subprocess.run([str(pos_bin)], capture_output=True, text=True, timeout=60)
(out / 'pos.log').write_text(p.stdout + p.stderr)
print('POS:', (p.stdout + p.stderr).strip())
assert p.returncode == 0 and 'PASS tb_g6lc_mmu_noncanon_hyp8' in p.stdout, 'positive failed'

mut1_bin = build('mut_noncanon', ['-DG6LC_MUT_MMU_NONCANON_WALK'])
m1 = subprocess.run([str(mut1_bin)], capture_output=True, text=True, timeout=60)
(out / 'mut_noncanon.log').write_text(m1.stdout + m1.stderr)
print('MUT_NONCANON:', (m1.stdout + m1.stderr).strip()[:400])
assert m1.returncode != 0 and 'FAIL NC_' in (m1.stdout + m1.stderr), 'noncanon mutation not caught'

mut2_bin = build('mut_pmp', ['-DG6LC_MUT_PMP_OVERWRITE_EX'])
m2 = subprocess.run([str(mut2_bin)], capture_output=True, text=True, timeout=60)
(out / 'mut_pmp.log').write_text(m2.stdout + m2.stderr)
print('MUT_PMP:', (m2.stdout + m2.stderr).strip()[:400])
assert m2.returncode != 0 and 'FAIL NC_LD_PMP_NOT_OVERWRITTEN' in (m2.stdout + m2.stderr), 'pmp mutation not caught'

mut3_bin = build('mut_stale', ['-DG6LC_MUT_MMU_STALE_MISS_WALK'])
m3 = subprocess.run([str(mut3_bin)], capture_output=True, text=True, timeout=60)
(out / 'mut_stale.log').write_text(m3.stdout + m3.stderr)
print('MUT_STALE:', (m3.stdout + m3.stderr).strip()[-350:])
assert m3.returncode != 0 and 'FAIL STALE_' in (m3.stdout + m3.stderr), 'stale-miss mutation not caught'

mut4_bin = build('mut_spec', ['-DG6LC_MUT_MMU_SPEC_WALK'])
m4 = subprocess.run([str(mut4_bin)], capture_output=True, text=True, timeout=60)
(out / 'mut_spec.log').write_text(m4.stdout + m4.stderr)
print('MUT_SPEC:', (m4.stdout + m4.stderr).strip()[-350:])
assert m4.returncode != 0 and 'FAIL SPEC_PROBE_MISS_NO_PTW' in (m4.stdout + m4.stderr), 'spec-walk mutation not caught'

mut5_bin = build('mut_walkex', ['-DG6LC_MUT_MMU_WALK_SPURIOUS_EX'])
m5 = subprocess.run([str(mut5_bin)], capture_output=True, text=True, timeout=60)
(out / 'mut_walkex.log').write_text(m5.stdout + m5.stderr)
print('MUT_WALKEX:', (m5.stdout + m5.stderr).strip()[-350:])
assert m5.returncode != 0 and 'FAIL CAN_FET_WALK_NO_SPURIOUS_EX' in (m5.stdout + m5.stderr), 'walk-ex mutation not caught'

mut6_bin = build('mut_privcur', ['-DG6LC_MUT_MMU_STLB_NO_PRIV_CUR'])
m6 = subprocess.run([str(mut6_bin)], capture_output=True, text=True, timeout=60)
(out / 'mut_privcur.log').write_text(m6.stdout + m6.stderr)
print('MUT_PRIVCUR:', (m6.stdout + m6.stderr).strip()[-350:])
assert m6.returncode != 0 and 'FAIL STLB_PRIV_SWITCH_NO_SPURIOUS_EX' in (m6.stdout + m6.stderr), 'privcur mutation not caught'

print('MMU_NONCANON_PMP_REMOTE_LEAF_PASS')
