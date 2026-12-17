#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
#
# End-to-end hyp8 IPC preflight, source-closure staging, and remote build+bench
# campaign launcher (scalar g6lc64_hyp8 + 4-core g6lc64_hyp8_mc @ DramLatency=80).
#
# Usage:
#   bash verif/regress/remote/hyp8/launch_hyp8_ipc_campaign.sh <tag-prefix> [--skip-local]
set -euo pipefail
export MSYS_NO_PATHCONV=1
export MSYS2_ARG_CONV_EXCL="*"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
cd "$ROOT"

PREFIX="${1:-hyp8-ipc4}"
SKIP_LOCAL="${2:-}"
CLOSURE_DIR="${CLOSURE_DIR:-build-platform/workspace/closure-${PREFIX}}"
DEST_ROOT="${DEST_ROOT:-${TMPDIR:-/tmp}/cva6-artifacts}"
HOST="${TH_HOST:-ovh_calltorch}"
VLT_DIR="${HYP8_VERILATOR_DIR:-/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo}"
RT_DIGEST="${HYP8_RUNTIME_DIGEST:-1248bcd5fbaec2640ef0ef0422a54d948618bb154c0f16a881b78b09b47786a4}"
if command -v python3 >/dev/null 2>&1 && python3 -c "import sys" >/dev/null 2>&1; then
  PYBIN=python3
else
  PYBIN=python
fi

mkdir -p "$DEST_ROOT" "$ROOT/.devin-tmp"

if [[ "$SKIP_LOCAL" != "--skip-local" ]]; then
  echo "=== [1/4] Local config legality + leaf benches ==="
  bash verif/regress/remote/hyp8/run_hyp8_cfg_check.sh
  bash verif/tb/uncore/run-axi-write-combiner.sh
  bash verif/tb/uncore/run-dram-latency.sh
  bash verif/regress/remote/hyp8/run_icache_atrans_leaf.sh
  bash verif/regress/remote/hyp8/run_loop_buffer_leaf.sh

  echo "=== [2/4] Local 3-target core + testharness Verilator lint ==="
  bash verif/regress/remote/hyp8/lint_hyp8_core_local.sh
  bash verif/regress/remote/hyp8/lint_hyp8_core_local.sh -DG6LC_HYP8_SMT2
  bash verif/regress/remote/hyp8/lint_hyp8_testharness_local.sh --mc
fi

echo "=== [3/4] Stage hyp8 source closure ($CLOSURE_DIR) ==="
"$PYBIN" verif/regress/remote/hyp8/build_closure.py "$CLOSURE_DIR" --mc

SCALAR_TAG="${PREFIX}-scalar"
MC_TAG="${PREFIX}-mc-lat80"

PULL_ARGS=()
if command -v rsync >/dev/null 2>&1; then
  PULL_ARGS=(--pull --pull-exclude-build)
fi

echo "=== [4/4] Launch detached remote builds ($SCALAR_TAG + $MC_TAG) ==="
nohup "$PYBIN" verif/regress/remote/testharness_proxy.py --host "$HOST" py verif/regress/remote/run_hyp8_integration.py \
  --data "$CLOSURE_DIR" --tag "$SCALAR_TAG" \
  --env HYP8_LINT_MC= --env HYP8_BUILD_JOBS=8 --env HYP8_LINT_TIMEOUT=5400 \
  --env HYP8_BUILD_TARGET=g6lc64_hyp8 --env HYP8_ALLOW_OVERLAP=1 \
  --env HYP8_BUILD_SNAPSHOT=0 --env HYP8_BUILD_SENTINEL=0 --env HYP8_BUILD_OPT_SLOW=-O0 \
  --env HYP8_VERILATOR_DIR="$VLT_DIR" --env HYP8_RUNTIME_DIR="$VLT_DIR/runtime" \
  --env HYP8_RUNTIME_DIGEST="$RT_DIGEST" --env HYP8_BUILD_PGO=0 \
  --env HYP8_BUILD_ALLOW_NOPGO=1 --env HYP8_BUILD_TUNING=off --env HYP8_BUILD_TIMEOUT=21600 \
  "${PULL_ARGS[@]}" --dest "$DEST_ROOT/$SCALAR_TAG" \
  > "$ROOT/.devin-tmp/${SCALAR_TAG}.proxy.log" 2>&1 < /dev/null &

nohup "$PYBIN" verif/regress/remote/testharness_proxy.py --host "$HOST" py verif/regress/remote/run_hyp8_integration.py \
  --data "$CLOSURE_DIR" --tag "$MC_TAG" \
  --env HYP8_LINT_MC= --env HYP8_BUILD_JOBS=20 --env HYP8_LINT_TIMEOUT=5400 \
  --env HYP8_BUILD_TARGET=g6lc64_hyp8_mc \
  --env SOFT_LADDER_BUILD_VLT_ARGS=-GDramLatency=80 --env BUILD_VLT_ARGS=-GDramLatency=80 \
  --env HYP8_BUILD_SNAPSHOT=0 --env HYP8_BUILD_SENTINEL=0 --env HYP8_BUILD_OPT_SLOW=-O0 \
  --env HYP8_ALLOW_OVERLAP=1 \
  --env HYP8_VERILATOR_DIR="$VLT_DIR" --env HYP8_RUNTIME_DIR="$VLT_DIR/runtime" \
  --env HYP8_RUNTIME_DIGEST="$RT_DIGEST" --env HYP8_BUILD_PGO=0 \
  --env HYP8_BUILD_ALLOW_NOPGO=1 --env HYP8_BUILD_TUNING=off --env HYP8_BUILD_TIMEOUT=21600 \
  "${PULL_ARGS[@]}" --dest "$DEST_ROOT/$MC_TAG" \
  > "$ROOT/.devin-tmp/${MC_TAG}.proxy.log" 2>&1 < /dev/null &

sleep 12
echo "--- $SCALAR_TAG proxy ---"
cat "$ROOT/.devin-tmp/${SCALAR_TAG}.proxy.log" || true
echo "--- $MC_TAG proxy ---"
cat "$ROOT/.devin-tmp/${MC_TAG}.proxy.log" || true
