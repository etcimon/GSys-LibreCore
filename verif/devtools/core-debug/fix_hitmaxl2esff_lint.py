import sys
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
RUN='/opt/testharness/runs/hyp8-witness-hitmaxl2esff-l2pfevict-l3d8q0'
SRC='/opt/testharness/src/closure-mc-hitmaxl2esff-l2pfevict-l3d8q0'
shell=f'''#!/usr/bin/env bash
set -euo pipefail
mkdir -p {RUN}/output/lint
exec >{RUN}/output/lint_driver.log 2>&1
export TH_DATA_DIR={SRC}
export TH_OUT_DIR={RUN}/output/lint
export HYP8_VERILATOR_DIR=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo
python3 {RUN}/run_hyp8_mc_lint.py
'''
r=th.Remote(th.HOST); r.start_master()
try:
 lp=Path('.devin-tmp/lint_hitmaxl2esff.sh'); lp.write_text(shell)
 r.push(lp,f'{RUN}/lint.sh')
 r.push(Path('.devin-tmp/run_hyp8_mc_lint.py'),f'{RUN}/run_hyp8_mc_lint.py')
 st=r.run(f'chmod +x {RUN}/lint.sh && echo LINT_SCRIPT_FIXED',check=False,capture=True,timeout=15)
 print(st.stdout,st.stderr)
finally:r.close()
