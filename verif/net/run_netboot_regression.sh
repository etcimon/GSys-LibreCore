#!/usr/bin/env bash
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# Durable orchestration for a full-system virtio-net regression:
#   1. build a manifest-pinned closure from this repository;
#   2. launch the remote pinned-toolchain model build;
#   3. compile and run the bare-metal witness set on the remote host.
#
# Usage:
#   TAG=hyp8-net-example-pgo-build verif/net/run_netboot_regression.sh
#
# Useful environment:
#   MODE=all|build|witnesses   default all
#   CLOSURE                    closure output/input directory
#   REUSE_CLOSURE=1            do not rebuild an existing closure
#   TESTS                      witness list for run_netboot_witnesses.sh
#   EXPECT_FAIL_TESTS          witness list expected to fail (negative control)
#   TH_REMOTE_HOST             ssh host alias, default ovh_calltorch
# plus the HYP8_NET_* controls documented in launch_netboot_model.sh.
set -euo pipefail

NET_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TAG=${TAG:?set TAG to the remote build tag}
MODE=${MODE:-all}
CLOSURE=${CLOSURE:-.devin-tmp/hyp8-net-closure-$TAG}
HOST=${TH_REMOTE_HOST:-ovh_calltorch}

run_witnesses() {
  "${PYTHON:-python3}" "$NET_DIR/exec_net_script_remote.py" \
    --host "$HOST" --script "$NET_DIR/run_netboot_witnesses.sh" \
    --env "TAG=$TAG" \
    --env "TESTS=${TESTS:-}" \
    --env "EXPECT_FAIL_TESTS=${EXPECT_FAIL_TESTS:-}" \
    --env "MAX_CYCLES=${MAX_CYCLES:-5000000}" \
    --env "TIMEOUT_SECONDS=${TIMEOUT_SECONDS:-240}"
}

build_model() {
  if [[ ! -f $CLOSURE/manifest.json || ${REUSE_CLOSURE:-0} != 1 ]]; then
    "$NET_DIR/build_netboot_closure.sh" "$CLOSURE"
  fi
  TAG=$TAG CLOSURE="$CLOSURE" "$NET_DIR/launch_netboot_model.sh"
}

case "$MODE" in
  all)
    build_model
    run_witnesses
    ;;
  build)
    build_model
    ;;
  witnesses)
    run_witnesses
    ;;
  *)
    echo "unknown MODE=$MODE (expected all, build, or witnesses)" >&2
    exit 2
    ;;
esac
