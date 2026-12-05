#!/usr/bin/env bash
set -euo pipefail
mkdir -p /opt/testharness/runs/hyp8-witness-hitmaxl2esff-l2pfevict-l3d8q0/output/lint
exec >/opt/testharness/runs/hyp8-witness-hitmaxl2esff-l2pfevict-l3d8q0/output/lint_driver.log 2>&1
export TH_DATA_DIR=/opt/testharness/src/closure-mc-hitmaxl2esff-l2pfevict-l3d8q0
export TH_OUT_DIR=/opt/testharness/runs/hyp8-witness-hitmaxl2esff-l2pfevict-l3d8q0/output/lint
export HYP8_VERILATOR_DIR=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo
python3 /opt/testharness/runs/hyp8-witness-hitmaxl2esff-l2pfevict-l3d8q0/run_hyp8_mc_lint.py
