#!/usr/bin/env bash
mkdir -p /opt/testharness/runs/hyp8-hpdautopf-lint/output
export TH_DATA_DIR=/opt/testharness/src/closure-mc-hpdpf4-hitmaxl2es
export TH_OUT_DIR=/opt/testharness/runs/hyp8-hpdautopf-lint/output
python3 -u /opt/testharness/runs/hyp8-hpdautopf-lint/scripts/run_hyp8_mc_lint.py > /opt/testharness/runs/hyp8-hpdautopf-lint/output/driver.log 2>&1
echo $? > /opt/testharness/runs/hyp8-hpdautopf-lint/output/rc
