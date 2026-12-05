import sys
from pathlib import Path
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

TAG='hyp8-eslean-pfsrc-tblint'
SRC='/opt/testharness/src/closure-mc-esleanlint'
BASE='/opt/testharness/src/closure-mc-pfsrclint'
RUN=f'/opt/testharness/runs/{TAG}'
launcher=f'''#!/usr/bin/env bash
set -euo pipefail
mkdir -p {RUN}/output
export TH_DATA_DIR={SRC}
export TH_OUT_DIR={RUN}/output
export HYP8_VERILATOR_DIR=/opt/testharness/src/verilator-g6lc-clkskip
python3 {RUN}/scripts/run_hyp8_mc_lint.py > {RUN}/output/driver.log 2>&1
echo $? > {RUN}/output/rc
'''
r=th.Remote(th.HOST); r.start_master()
try:
    pre=r.run(f'if [ ! -d {SRC} ]; then cp -a {BASE} {SRC}; fi && mkdir -p {RUN}/output {RUN}/scripts && echo COPY_OK',check=False,capture=True,timeout=120)
    print(pre.stdout)
    if pre.returncode: raise SystemExit(pre.stderr)
    es=Path('.devin-tmp/g6lc_l2_top.earlyserve_clean.sv')
    if not es.is_file(): raise SystemExit('missing earlyserve_clean')
    for rel in [
      'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/l2_cache/g6lc_l2_top.sv',
      'corev_apu/l2_cache/g6lc_l2_top.sv',
    ]:
      # root copy may not exist in this closure; create its parent harmlessly
      d='/'.join(rel.split('/')[:-1])
      r.run(f'mkdir -p {SRC}/{d}',check=False,capture=True,timeout=20)
      r.push(es,f'{SRC}/{rel}')
    r.push(Path('.devin-tmp/run_hyp8_mc_lint.py'),f'{RUN}/scripts/run_hyp8_mc_lint.py')
    lp=Path('.devin-tmp/eslean_lint_remote.sh'); lp.write_text(launcher)
    r.push(lp,f'{RUN}/launch.sh')
    st=r.run(f'chmod +x {RUN}/launch.sh && cd {RUN} && nohup ./launch.sh >/dev/null 2>&1 & echo LINT_LAUNCHED',check=False,capture=True,timeout=30)
    print(st.stdout,st.stderr)
finally:
    r.close()
print('LAUNCHED',TAG)
