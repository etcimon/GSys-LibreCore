
import sys
from pathlib import Path
sys.path.insert(0, '/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th

TAG='hyp8-hitmax-promolint'
SRC='/opt/testharness/src/closure-mc-hitmax-promolint'
BASE='/opt/testharness/src/closure-mc-l3pf4xpgqr'
RUN=f'/opt/testharness/runs/{TAG}'
files=[
 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/config_pkg.sv',
 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/build_config_pkg.sv',
 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/g6lc64_hyp8_config_pkg.sv',
 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/g6lc64_hyp8_mc_config_pkg.sv',
 'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_cluster.sv',
]
launcher=f"""#!/usr/bin/env bash
set -euo pipefail
mkdir -p {RUN}/output
export TH_DATA_DIR={SRC}
export TH_OUT_DIR={RUN}/output
python3 {RUN}/scripts/run_hyp8_mc_lint.py > {RUN}/output/driver.log 2>&1
echo $? > {RUN}/output/rc
"""
r=th.Remote(th.HOST); r.start_master()
try:
 pre=r.run(f'(test -d {SRC} || cp -a {BASE} {SRC}) && mkdir -p {RUN}/output {RUN}/scripts && echo COPY_OK',check=False,capture=True,timeout=120)
 print(pre.stdout)
 if pre.returncode: raise SystemExit(pre.stderr)
 for rel in files:
  lp=Path('/mnt/e/cva6')/rel
  if not lp.is_file(): raise SystemExit(f'missing {lp}')
  r.push(lp,f'{SRC}/{rel}')
 r.push(Path('/mnt/e/cva6/.devin-tmp/run_hyp8_mc_lint.py'),f'{RUN}/scripts/run_hyp8_mc_lint.py')
 lp=Path('/mnt/e/cva6/.devin-tmp/hitmax_lint_remote.sh'); lp.write_text(launcher)
 r.push(lp,f'{RUN}/launch.sh')
 st=r.run(f'chmod +x {RUN}/launch.sh && cd {RUN} && nohup ./launch.sh >/dev/null 2>&1 & echo LINT_LAUNCHED',check=False,capture=True,timeout=30)
 print(st.stdout,st.stderr)
finally:
 r.close()
print('LAUNCHED',TAG)
