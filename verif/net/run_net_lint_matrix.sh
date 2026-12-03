#!/usr/bin/env bash
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# Run the valid production network PHY/data-width lint matrix. Execute on a
# host with the pinned Verilator toolchain; SRC may be a repository checkout
# or a manifest-pinned hyp8 closure.
#
# Environment:
#   SRC      source root/closure, default current directory
#   OUT_DIR  lint log directory, default /tmp/g6lc-net-lint-matrix
set -u

NET_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SRC=${SRC:-$PWD}
OUT_DIR=${OUT_DIR:-/tmp/g6lc-net-lint-matrix}
mkdir -p "$OUT_DIR"

failures=0
printf 'NET_LINT_MATRIX_START %s src=%s\n' "$(date -Is)" "$SRC"
for spec in 8:0 8:1 64:0 64:2 64:3 64:4; do
  width=${spec%%:*}
  mode=${spec##*:}
  log=$OUT_DIR/g6lc-net-w${width}-phy${mode}-lint.log
  SRC=$SRC LOG=$log NET_DATA_WIDTH=$width NET_PHY_MODE=$mode \
    "$NET_DIR/run_soc_net_lint.sh" >/dev/null 2>&1
  rc=$?
  errors=$(grep -c '%Error' "$log" 2>/dev/null || true)
  warnings=$(grep -c '%Warning' "$log" 2>/dev/null || true)
  printf 'NET_LINT width=%s phy_mode=%s rc=%s errors=%s warnings=%s log=%s\n' \
    "$width" "$mode" "$rc" "$errors" "$warnings" "$log"
  if (( rc != 0 || errors != 0 )); then failures=$((failures + 1)); fi
done

if (( failures )); then
  printf 'NET_LINT_MATRIX_FAILED count=%s %s\n' "$failures" "$(date -Is)"
  exit 1
fi
printf 'NET_LINT_MATRIX_PASS %s\n' "$(date -Is)"
