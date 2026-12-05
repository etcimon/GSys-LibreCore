#!/usr/bin/env bash
set -euo pipefail
mkdir -p /opt/testharness/runs/hyp8-eslean-pfsrc-tblint/output
export TH_DATA_DIR=/opt/testharness/src/closure-mc-esleanlint
export TH_OUT_DIR=/opt/testharness/runs/hyp8-eslean-pfsrc-tblint/output
export HYP8_VERILATOR_DIR=/opt/testharness/src/verilator-g6lc-clkskip
python3 /opt/testharness/runs/hyp8-eslean-pfsrc-tblint/scripts/run_hyp8_mc_lint.py > /opt/testharness/runs/hyp8-eslean-pfsrc-tblint/output/driver.log 2>&1
echo $? > /opt/testharness/runs/hyp8-eslean-pfsrc-tblint/output/rc
