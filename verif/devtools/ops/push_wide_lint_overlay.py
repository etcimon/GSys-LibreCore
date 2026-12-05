import sys
from pathlib import Path
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

root = Path('/mnt/e/cva6')
files = [
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_soc.sv',
    'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/config_pkg.sv',
    'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/build_config_pkg.sv',
    'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/g6lc64_hyp8_config_pkg.sv',
    'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/g6lc64_hyp8_mc_config_pkg.sv',
    'verif/regress/remote/hyp8/Flist.hyp8_sim',
    'verif/regress/remote/hyp8/Flist.hyp8_mc_sim',
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/tb/g6lc_peripherals.sv',
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/tb/g6lc_testharness.sv',
]
netdir = Path('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net')
files += [str(p) for p in sorted(netdir.glob('*.sv'))]
missing = [f for f in files if not (root / f).is_file()]
if missing:
    raise SystemExit('missing overlay files: ' + ', '.join(missing))
listfile = root / '.devin-tmp/wide-lint-overlay-files.txt'
listfile.write_text('\n'.join(files) + '\n')
rem = th.Remote('ovh_calltorch')
rem.start_master()
try:
    rem.run('rm -rf /opt/testharness/runs/hyp8-net-wide-lint-source && cp -a /opt/testharness/runs/hyp8-net-netboot5-pgo-build/output/source /opt/testharness/runs/hyp8-net-wide-lint-source', timeout=60)
    rem.push_tree(root, listfile, '/opt/testharness/runs/hyp8-net-wide-lint-source')
    print('WIDE_LINT_OVERLAY_PUSHED', len(files))
finally:
    rem.close()
