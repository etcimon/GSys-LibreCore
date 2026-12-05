#!/usr/bin/env bash
set -euo pipefail
cd /mnt/e/cva6
VLT=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo
export HYP8_RUNTIME_DIR=$VLT/runtime
export HYP8_RUNTIME_DIGEST=1248bcd5fbaec2640ef0ef0422a54d948618bb154c0f16a881b78b09b47786a4
export HYP8_VERILATOR_DIR=$VLT
export HYP8_LINT_TIMEOUT=1800
export HYP8_BUILD_TARGET=g6lc64_hyp8_netboot
export HYP8_NET_DATA_WIDTH=64
export SOFT_LADDER_BUILD_TARGET=g6lc64_hyp8_netboot
export HYP8_NET_CACHE_INVAL_EN=0
export HYP8_NET_SERIAL_LOOPBACK=1
exec python3 verif/regress/remote/testharness_proxy.py --timeout 0 py \
  --tag hyp8-net-netboot32-usedctr-noinval-pgo-build \
  --data .devin-tmp/hyp8-net-closure-netboot31-usedctr \
  --env HYP8_RUNTIME_DIR=$HYP8_RUNTIME_DIR \
  --env HYP8_RUNTIME_DIGEST=$HYP8_RUNTIME_DIGEST \
  --env HYP8_VERILATOR_DIR=$HYP8_VERILATOR_DIR \
  --env HYP8_LINT_TIMEOUT=$HYP8_LINT_TIMEOUT \
  --env HYP8_ALLOW_OVERLAP=1 \
  --env HYP8_BUILD_TARGET=$HYP8_BUILD_TARGET \
  --env HYP8_NET_DATA_WIDTH=$HYP8_NET_DATA_WIDTH \
  --env HYP8_NET_CACHE_INVAL_EN=$HYP8_NET_CACHE_INVAL_EN \
  --env HYP8_NET_SERIAL_LOOPBACK=$HYP8_NET_SERIAL_LOOPBACK \
  --env SOFT_LADDER_BUILD_TARGET=$SOFT_LADDER_BUILD_TARGET \
  verif/regress/remote/run_hyp8_integration.py
