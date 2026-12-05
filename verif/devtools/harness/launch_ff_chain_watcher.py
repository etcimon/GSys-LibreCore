import sys
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
TAG='hyp8-witness-hitmaxl2esff-l2pfevict-l3d8q0'
RUN=f'/opt/testharness/runs/{TAG}'
W='/opt/testharness/runs/hitmaxl2esff-chain-watcher'
script=f'''#!/usr/bin/env bash
set -u
mkdir -p {W}
exec >{W}/watcher.log 2>&1
# Wait for lint completion, then launch the build only on a full-cluster pass.
for i in $(seq 1 60); do
  if ! pgrep -f 'run_hyp8_mc_lint.py' >/dev/null; then
    if grep -q HYP8_MC_FULL_CLUSTER_LINT_PASS {RUN}/output/lint_driver.log 2>/dev/null; then
      echo LINT_PASS $(date -Is)
      if test -x {RUN}/output/model/Variane_testharness || test -f {RUN}/results.json; then
        echo BUILD_ALREADY_DONE_OR_RUNNING
      else
        cd {RUN}
        setsid ./launch.sh </dev/null >/dev/null 2>&1 &
        echo BUILD_LAUNCHED $(date -Is)
      fi
      exit 0
    fi
    if test -s {RUN}/output/lint_driver.log; then
      echo LINT_FAILED_OR_INCOMPLETE $(date -Is)
      tail -20 {RUN}/output/lint_driver.log
      exit 1
    fi
  fi
  echo WAIT_LINT $i $(date -Is)
  sleep 30
done
echo TIMEOUT_LINT
exit 2
'''
r=th.Remote(th.HOST); r.start_master()
try:
 lp=Path('.devin-tmp/hitmaxl2esff_chain_watcher.sh'); lp.write_text(script)
 r.push(lp,f'{W}.sh')
 st=r.run(f"chmod +x {W}.sh; setsid {W}.sh </dev/null >/dev/null 2>&1 & echo START_PID=$!",check=False,capture=True,timeout=15)
 print(st.stdout,st.stderr)
finally:r.close()
