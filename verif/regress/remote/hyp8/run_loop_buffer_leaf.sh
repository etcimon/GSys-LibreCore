#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
#
# Directed leaf runner for hyp8 g6lc_loop_buffer:
#   Tests post-ov2 epoch re-arm + II=1.0 wrap-around streaming replay at both
#   DATA_W=64 (8-byte parcel) and DATA_W=128 (16-byte full-line parcel).
set -euo pipefail
ulimit -c 0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
HYP="${HYP_CORE_DIR:-$ROOT/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core}"
OUT="${OUT_DIR:-${TMPDIR:-/tmp}/hyp8-lbuf-leaf}"
VERILATOR="${VERILATOR:-verilator}"
if ! command -v "$VERILATOR" >/dev/null 2>&1; then
  echo "SKIP no verilator"
  exit 0
fi
mkdir -p "$OUT"

for DW in 64 128; do
  MDIR="$OUT/dw${DW}"
  mkdir -p "$MDIR"
  "$VERILATOR" --binary --timing --threads 1 --assert -Wno-fatal -Werror-LATCH -Werror-UNOPTFLAT \
    -Wno-DECLFILENAME -Wno-UNUSED -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-TIMESCALEMOD \
    -GDATA_W="$DW" -I"$HYP/include" \
    "$HYP/include/config_pkg.sv" \
    "$HYP/include/build_config_pkg.sv" \
    "$HYP/include/g6lc_hyp_pkg.sv" \
    "$HYP/include/g6lc64_hyp8_config_pkg.sv" \
    "$HYP/include/riscv_pkg.sv" \
    "$HYP/include/g6lc_core_pkg.sv" \
    "$HYP/frontend/g6lc_loop_buffer.sv" \
    "$ROOT/verif/tb/core/tb_g6lc_loop_buffer_rearm_hyp8.sv" \
    --top-module tb_g6lc_loop_buffer_rearm_hyp8 -Mdir "$MDIR" -o sim > "$MDIR/build.log" 2>&1
  "$MDIR/sim" | tee "$MDIR/run.log"
  grep -q "^PASS tb_g6lc_loop_buffer_rearm_hyp8" "$MDIR/run.log"
done
echo "PASS run_loop_buffer_leaf (DATA_W=64 and DATA_W=128 II=1.0)"
