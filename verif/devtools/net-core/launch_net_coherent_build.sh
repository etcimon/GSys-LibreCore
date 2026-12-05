#!/usr/bin/env bash
set -euo pipefail
cd /mnt/e/cva6
VLT=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo
export HYP8_RUNTIME_DIR=$VLT/runtime
export HYP8_RUNTIME_DIGEST=1248bcd5fbaec2640ef0ef0422a54d948618bb154c0f16a881b78b09b47786a4
export HYP8_VERILATOR_DIR=$VLT
export HYP8_LINT_TIMEOUT=1800
exec python3 verif/regress/remote/testharness_proxy.py --timeout 0 py \
  --tag hyp8-net-coherent-pgo-build \
  --data .devin-tmp/hyp8-net-closure-coherent \
  --env HYP8_RUNTIME_DIR=$HYP8_RUNTIME_DIR \
  --env HYP8_RUNTIME_DIGEST=$HYP8_RUNTIME_DIGEST \
  --env HYP8_VERILATOR_DIR=$HYP8_VERILATOR_DIR \
  --env HYP8_LINT_TIMEOUT=$HYP8_LINT_TIMEOUT \
  --env HYP8_ALLOW_OVERLAP=1 \
  verif/regress/remote/run_hyp8_integration.py
