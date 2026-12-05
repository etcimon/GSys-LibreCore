#!/usr/bin/env bash
set -euo pipefail
cd /mnt/e/cva6
python3 verif/regress/remote/hyp8/build_closure.py .devin-tmp/hyp8-net-closure-current >/tmp/hyp8-net-closure.log 2>&1
export HYP8_RUNTIME_DIR=/opt/testharness/src/verilator-g6lc
export HYP8_RUNTIME_DIGEST=e900ec451629715860e4faffdce5127f5f118ddcaa433125b79f12d3cbb718f8
export HYP8_VERILATOR_DIR=/opt/testharness/src/verilator-g6lc
export HYP8_LINT_TIMEOUT=1800
exec python3 verif/regress/remote/testharness_proxy.py --timeout 0 py \
  --tag hyp8-net-integ-build2 \
  --data .devin-tmp/hyp8-net-closure-current \
  --env HYP8_RUNTIME_DIR=$HYP8_RUNTIME_DIR \
  --env HYP8_RUNTIME_DIGEST=$HYP8_RUNTIME_DIGEST \
  --env HYP8_VERILATOR_DIR=$HYP8_VERILATOR_DIR \
  --env HYP8_LINT_TIMEOUT=$HYP8_LINT_TIMEOUT \
  verif/regress/remote/run_hyp8_integration.py
