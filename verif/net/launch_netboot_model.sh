#!/usr/bin/env bash
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# Launch a pinned-toolchain remote hyp8 network model build.
#
# Required environment:
#   TAG       remote run tag, for example hyp8-net-mychanges-pgo-build
#   CLOSURE   local closure directory produced by build_netboot_closure.sh
#
# Optional environment:
#   HYP8_NET_DATA_WIDTH       64 (default) or 8
#   HYP8_NET_CACHE_INVAL_EN   1 (default) or 0
#   HYP8_NET_XGMII_LOOPBACK   1 to force the lane-aware XGMII full-system seam
#   HYP8_NET_PCS_LOOPBACK     1 to force the scrambled PCS full-system seam
#   HYP8_NET_GEARBOX_LOOPBACK 1 to force the gearbox/PCS full-system seam
#   HYP8_NET_SERIAL_LOOPBACK  1 to force the serial-reference PCS/PMA seam
#   HYP8_NET_DEVICE_FEATURES  virtio feature bitmap override
#   HYP8_NET_MAC_BASE         first port MAC address override
set -euo pipefail

# MSYS2/Git-Bash rewrites environment values that look like POSIX paths when
# starting the native Windows Python/ssh executables. Remote toolchain paths
# such as /opt/testharness/... must survive unchanged; otherwise the remote
# runner receives C:/Program Files/Git/opt/... and fails before lint. The
# exclusion is ignored on Linux/macOS.
export MSYS2_ENV_CONV_EXCL="${MSYS2_ENV_CONV_EXCL:-*}"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
TAG=${TAG:?set TAG to the remote build tag}
CLOSURE=${CLOSURE:?set CLOSURE to the local closure directory}
VLT=${HYP8_VERILATOR_DIR:-/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo}
HYP8_RUNTIME_DIR=${HYP8_RUNTIME_DIR:-$VLT/runtime}
HYP8_RUNTIME_DIGEST=${HYP8_RUNTIME_DIGEST:-1248bcd5fbaec2640ef0ef0422a54d948618bb154c0f16a881b78b09b47786a4}
HYP8_LINT_TIMEOUT=${HYP8_LINT_TIMEOUT:-1800}
HYP8_BUILD_TARGET=${HYP8_BUILD_TARGET:-g6lc64_hyp8_netboot}
SOFT_LADDER_BUILD_TARGET=${SOFT_LADDER_BUILD_TARGET:-$HYP8_BUILD_TARGET}
HYP8_NET_DATA_WIDTH=${HYP8_NET_DATA_WIDTH:-64}
HYP8_NET_CACHE_INVAL_EN=${HYP8_NET_CACHE_INVAL_EN:-1}

cd "$ROOT"
env_args=(
  --env "HYP8_RUNTIME_DIR=$HYP8_RUNTIME_DIR"
  --env "HYP8_RUNTIME_DIGEST=$HYP8_RUNTIME_DIGEST"
  --env "HYP8_VERILATOR_DIR=$VLT"
  --env "HYP8_LINT_TIMEOUT=$HYP8_LINT_TIMEOUT"
  --env "HYP8_ALLOW_OVERLAP=${HYP8_ALLOW_OVERLAP:-1}"
  --env "HYP8_BUILD_TARGET=$HYP8_BUILD_TARGET"
  --env "SOFT_LADDER_BUILD_TARGET=$SOFT_LADDER_BUILD_TARGET"
  --env "HYP8_NET_DATA_WIDTH=$HYP8_NET_DATA_WIDTH"
  --env "HYP8_NET_CACHE_INVAL_EN=$HYP8_NET_CACHE_INVAL_EN"
)
for name in \
  HYP8_NET_XGMII_LOOPBACK HYP8_NET_PCS_LOOPBACK \
  HYP8_NET_GEARBOX_LOOPBACK HYP8_NET_SERIAL_LOOPBACK \
  HYP8_NET_DEVICE_FEATURES HYP8_NET_MAC_BASE; do
  if [[ -n "${!name:-}" ]]; then
    env_args+=(--env "$name=${!name}")
  fi
done

exec "${PYTHON:-python3}" verif/regress/remote/testharness_proxy.py --timeout 0 py \
  --tag "$TAG" \
  --data "$CLOSURE" \
  "${env_args[@]}" \
  verif/regress/remote/run_hyp8_integration.py
