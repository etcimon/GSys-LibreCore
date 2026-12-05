import shutil
from pathlib import Path

ROOT = Path('.')
DST = Path('.devin-tmp/coh-closure')
if DST.exists():
    shutil.rmtree(DST)

files = [
    'verif/tb/l2/tb_g6lc_l2.sv',
    'verif/tb/l2/tb_g6lc_coherence_hub.sv',
    'core/include/config_pkg.sv',
    'core/include/cva6_config_pkg.sv',
    'core/include/riscv_pkg.sv',
    'core/include/ariane_pkg.sv',
    'core/include/g6lc_pkg.sv',
    'vendor/pulp-platform/axi/src/axi_pkg.sv',
    'vendor/pulp-platform/axi/src/axi_cut.sv',
    'vendor/pulp-platform/common_cells/src/spill_register.sv',
    'vendor/pulp-platform/common_cells/src/spill_register_flushable.sv',
    'vendor/pulp-platform/tech_cells_generic/src/rtl/tc_sram.sv',
    'vendor/pulp-platform/tech_cells_generic/src/rtl/tc_clk.sv',
]
dirs = [
    'core/include',
    'corev_apu/include',
    'vendor/pulp-platform/axi/include',
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/coherence',
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/l2_cache',
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/l3_cache',
]
n = 0
for f in files:
    src = ROOT / f
    dst = DST / f
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(src, dst)
    n += 1
for d in dirs:
    for p in (ROOT / d).rglob('*'):
        if p.is_file() and p.suffix in ('.sv', '.svh', '.v'):
            rel = p.relative_to(ROOT)
            dst = DST / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(p, dst)
            n += 1
print(f'coh-closure staged: {n} files')
