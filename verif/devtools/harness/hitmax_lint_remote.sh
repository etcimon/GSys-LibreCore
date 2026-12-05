#!/usr/bin/env bash
set -euo pipefail
mkdir -p /opt/testharness/runs/hyp8-hitmax-promolint/output
export TH_DATA_DIR=/opt/testharness/src/closure-mc-hitmax-promolint
export TH_OUT_DIR=/opt/testharness/runs/hyp8-hitmax-promolint/output
python3 /opt/testharness/runs/hyp8-hitmax-promolint/scripts/run_hyp8_mc_lint.py > /opt/testharness/runs/hyp8-hitmax-promolint/output/driver.log 2>&1
echo $? > /opt/testharness/runs/hyp8-hitmax-promolint/output/rc
