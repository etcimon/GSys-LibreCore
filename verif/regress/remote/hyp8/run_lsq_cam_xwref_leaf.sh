#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
#
# hyp8 LSQ CAM-bank Zicclsm cross-word reference leaf:
#   1. positive: PASS tb_g6lc_lsq_cam_xwref_hyp8
#   2. -DG6LC_MUT_LSQ_NO_ZICCLSM_CROSSWORD: cross-word match is lost
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
HYP="${HYP_CORE_DIR:-$ROOT/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core}"
OUT="${OUT_DIR:-${TMPDIR:-/tmp}/hyp8-lsq-cam-xwref}"
if ! command -v verilator >/dev/null 2>&1; then echo "SKIP no verilator"; exit 0; fi
mkdir -p "$OUT"
SRCS=(
  "$HYP/include/config_pkg.sv"
  "$HYP/include/build_config_pkg.sv"
  "$HYP/include/g6lc_hyp_pkg.sv"
  "$HYP/include/g6lc64_hyp8_mc_config_pkg.sv"
  "$HYP/include/riscv_pkg.sv"
  "$HYP/include/g6lc_core_pkg.sv"
  "$HYP/ooo/g6lc_lsq_cam_bank.sv"
  "$ROOT/verif/tb/core/tb_g6lc_lsq_cam_xwref_hyp8.sv"
)
build() {
  verilator --binary --timing --assert -Wno-fatal -Wno-TIMESCALEMOD -Wno-UNUSED -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND \
    -Wno-PINCONNECTEMPTY -Wno-CASEINCOMPLETE -Wno-UNOPTFLAT -Wno-DECLFILENAME -Werror-LATCH \
    -I"$HYP/include" -I"$HYP/ooo" \
    "${SRCS[@]}" --top-module tb_g6lc_lsq_cam_xwref_hyp8 -Mdir "$OUT/$1" -o tb ${2:-} > "$OUT/$1.build.log" 2>&1 \
    || { grep -m10 '%Error' "$OUT/$1.build.log" || tail -20 "$OUT/$1.build.log"; exit 1; }
}
build pos
"$OUT/pos/tb" | tee "$OUT/pos.log" | grep -q "^PASS tb_g6lc_lsq_cam_xwref_hyp8" \
  || { echo "FAIL positive"; tail -8 "$OUT/pos.log"; exit 1; }
build mut "-DG6LC_MUT_LSQ_NO_ZICCLSM_CROSSWORD"
set +e
"$OUT/mut/tb" > "$OUT/mut.log" 2>&1
set -e
grep -q "FAIL XW_CAM_MATCH\|equiv cambe" "$OUT/mut.log" \
  || { echo "FAIL mutation G6LC_MUT_LSQ_NO_ZICCLSM_CROSSWORD not caught"; tail -5 "$OUT/mut.log"; exit 1; }
grep "^PASS" "$OUT/pos.log"
echo "PASS run_lsq_cam_xwref_leaf (positive, no-crossword mutation caught)"
