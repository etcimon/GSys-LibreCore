#!/usr/bin/env bash
mkdir -p /opt/testharness/runs/hyp8-hitmaxl2esl1-lint/output
export TH_DATA_DIR=/opt/testharness/src/closure-mc-hitmaxl2esl1-l2pfevict-l3d8q0
export TH_OUT_DIR=/opt/testharness/runs/hyp8-hitmaxl2esl1-lint/output
python3 -u /opt/testharness/runs/hyp8-hitmaxl2esl1-lint/run_hyp8_mc_lint.py > /opt/testharness/runs/hyp8-hitmaxl2esl1-lint/output/driver.log 2>&1
echo $? > /opt/testharness/runs/hyp8-hitmaxl2esl1-lint/output/rc
