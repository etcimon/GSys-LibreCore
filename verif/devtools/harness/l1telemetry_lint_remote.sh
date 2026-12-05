#!/usr/bin/env bash
mkdir -p /opt/testharness/runs/hyp8-l1telemetry-lint/output
export TH_DATA_DIR=/opt/testharness/src/closure-mc-l1telemetry
export TH_OUT_DIR=/opt/testharness/runs/hyp8-l1telemetry-lint/output
python3 /opt/testharness/runs/hyp8-l1telemetry-lint/scripts/run_hyp8_mc_lint.py > /opt/testharness/runs/hyp8-l1telemetry-lint/output/driver.log 2>&1
echo $? > /opt/testharness/runs/hyp8-l1telemetry-lint/output/rc
