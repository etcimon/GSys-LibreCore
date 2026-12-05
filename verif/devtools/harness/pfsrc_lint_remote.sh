#!/usr/bin/env bash
set -euo pipefail
mkdir -p /opt/testharness/runs/hyp8-pfsrc3-tblint/output
export TH_DATA_DIR=/opt/testharness/src/closure-mc-pfsrc3lint
export TH_OUT_DIR=/opt/testharness/runs/hyp8-pfsrc3-tblint/output
export HYP8_VERILATOR_DIR=/opt/testharness/src/verilator-g6lc-clkskip
python3 /opt/testharness/runs/hyp8-pfsrc3-tblint/scripts/run_hyp8_mc_lint.py > /opt/testharness/runs/hyp8-pfsrc3-tblint/output/driver.log 2>&1
echo $? > /opt/testharness/runs/hyp8-pfsrc3-tblint/output/rc
