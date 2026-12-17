#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
#
# Elaborates build_config + check_cfg across all three hyp8 profiles
# (scalar, smt2, mc) using verif/tb/core/tb_g6lc_cfg_check.sv.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
HYP="${HYP_INC_DIR:-$ROOT/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include}"
OUT="${OUT_DIR:-${TMPDIR:-/tmp}/hyp8-cfg-check}"
VERILATOR="${VERILATOR:-verilator}"
if ! command -v "$VERILATOR" >/dev/null 2>&1; then
  echo "SKIP no verilator"
  exit 0
fi
mkdir -p "$OUT"

idx=0
for SPEC in \
  "g6lc64_hyp8_config_pkg.sv|" \
  "g6lc64_hyp8_config_pkg.sv|-DG6LC_HYP8_SMT2" \
  "g6lc64_hyp8_mc_config_pkg.sv|-DG6LC_HYP8_MC"; do
  PKG="${SPEC%%|*}"
  DEF="${SPEC#*|}"
  idx=$((idx + 1))
  MDIR="$OUT/p${idx}"
  mkdir -p "$MDIR"
  echo "=== [cfg-check] $PKG ${DEF:-scalar} ==="
  # shellcheck disable=SC2086
  "$VERILATOR" --binary --assert -Wno-fatal $DEF -I"$HYP" \
    "$HYP/config_pkg.sv" \
    "$HYP/build_config_pkg.sv" \
    "$HYP/g6lc_hyp_pkg.sv" \
    "$HYP/$PKG" \
    "$ROOT/verif/tb/core/tb_g6lc_cfg_check.sv" \
    --top-module tb_g6lc_cfg_check -Mdir "$MDIR" -o sim > "$MDIR/build.log" 2>&1
  "$MDIR/sim" | tee "$MDIR/run.log"
  grep -q "^PASS tb_g6lc_cfg_check" "$MDIR/run.log"
done
echo "PASS run_hyp8_cfg_check (scalar, smt2, mc)"
