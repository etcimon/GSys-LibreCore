#!/usr/bin/env bash
set -u
mkdir -p /opt/testharness/runs/hitmaxl2esff-chain-watcher
exec >/opt/testharness/runs/hitmaxl2esff-chain-watcher/watcher.log 2>&1
# Wait for lint completion, then launch the build only on a full-cluster pass.
for i in $(seq 1 60); do
  if ! pgrep -f 'run_hyp8_mc_lint.py' >/dev/null; then
    if grep -q HYP8_MC_FULL_CLUSTER_LINT_PASS /opt/testharness/runs/hyp8-witness-hitmaxl2esff-l2pfevict-l3d8q0/output/lint_driver.log 2>/dev/null; then
      echo LINT_PASS $(date -Is)
      if test -x /opt/testharness/runs/hyp8-witness-hitmaxl2esff-l2pfevict-l3d8q0/output/model/Variane_testharness || test -f /opt/testharness/runs/hyp8-witness-hitmaxl2esff-l2pfevict-l3d8q0/results.json; then
        echo BUILD_ALREADY_DONE_OR_RUNNING
      else
        cd /opt/testharness/runs/hyp8-witness-hitmaxl2esff-l2pfevict-l3d8q0
        setsid ./launch.sh </dev/null >/dev/null 2>&1 &
        echo BUILD_LAUNCHED $(date -Is)
      fi
      exit 0
    fi
    if test -s /opt/testharness/runs/hyp8-witness-hitmaxl2esff-l2pfevict-l3d8q0/output/lint_driver.log; then
      echo LINT_FAILED_OR_INCOMPLETE $(date -Is)
      tail -20 /opt/testharness/runs/hyp8-witness-hitmaxl2esff-l2pfevict-l3d8q0/output/lint_driver.log
      exit 1
    fi
  fi
  echo WAIT_LINT $i $(date -Is)
  sleep 30
done
echo TIMEOUT_LINT
exit 2
