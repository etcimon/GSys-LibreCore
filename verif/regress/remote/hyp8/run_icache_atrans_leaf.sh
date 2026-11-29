#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
#
# hyp8 g6lc_icache + pmp_data_if early translation launch leaf:
#   1. positive: PASS tb_g6lc_icache_atrans_hyp8 (2.0 cy/win, 4KB cross, PMP deny, kill_s1)
#   2. +oracle_negative: fails ICACHE_ATRANS_CADENCE
#   3. -DG6LC_MUT_ICACHE_LATE_ATRANS: reverts to vaddr_q -> 3.0 cy/win -> fails ICACHE_ATRANS_CADENCE
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
HYP="${HYP_CORE_DIR:-$ROOT/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core}"
TP="$ROOT/build-platform/workspace/hyp/hyp_redesign_core_8fo4/third_party"
OUT="${OUT_DIR:-${TMPDIR:-/tmp}/hyp8-icache-atrans}"
if ! command -v verilator >/dev/null 2>&1; then echo "SKIP no verilator"; exit 0; fi
mkdir -p "$OUT"
SRCS=(
  "$HYP/include/config_pkg.sv"
  "$HYP/include/build_config_pkg.sv"
  "$HYP/include/g6lc_hyp_pkg.sv"
  "$HYP/include/g6lc64_hyp8_mc_config_pkg.sv"
  "$HYP/include/riscv_pkg.sv"
  "$HYP/include/g6lc_core_pkg.sv"
  "$HYP/include/wt_cache_pkg.sv"
  "$TP/vendor/pulp-platform/common_cells/src/cf_math_pkg.sv"
  "$HYP/hyp_cells/g6lc_hyp_lfsr.sv"
  "$HYP/hyp_cells/g6lc_hyp_lzc.sv"
  "$TP/vendor/pulp-platform/tech_cells_generic/src/rtl/tc_sram.sv"
  "$TP/common/local/util/tc_sram_wrapper_cache_techno.sv"
  "$TP/common/local/util/tc_sram_wrapper.sv"
  "$TP/common/local/util/sram.sv"
  "$TP/common/local/util/sram_cache.sv"
  "$HYP/cache_subsystem/g6lc_way_predictor.sv"
  "$HYP/cache_subsystem/g6lc_icache.sv"
  "$HYP/pmp/src/pmp_entry.sv"
  "$HYP/pmp/src/pmp.sv"
  "$HYP/pmp/src/pmp_data_if.sv"
  "$ROOT/verif/tb/core/tb_g6lc_icache_atrans_hyp8.sv"
)
build() {
  verilator --binary --timing --assert -Wno-fatal -Wno-TIMESCALEMOD -Wno-UNUSED -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND \
    -Wno-PINCONNECTEMPTY -Wno-CASEINCOMPLETE -Wno-UNOPTFLAT -Wno-DECLFILENAME -Werror-LATCH \
    -DG6LC_FETCH_B -I"$HYP/include" \
    "${SRCS[@]}" --top-module tb_g6lc_icache_atrans_hyp8 -Mdir "$OUT/$1" -o tb ${2:-} > "$OUT/$1.build.log" 2>&1 \
    || { grep -m15 '%Error' "$OUT/$1.build.log" || tail -25 "$OUT/$1.build.log"; exit 1; }
}
build pos
"$OUT/pos/tb" | tee "$OUT/pos.log" | grep -q "^PASS tb_g6lc_icache_atrans_hyp8" \
  || { echo "FAIL positive"; tail -10 "$OUT/pos.log"; exit 1; }
set +e
"$OUT/pos/tb" +oracle_negative > "$OUT/neg.log" 2>&1
grep -q "ICACHE_ATRANS_CADENCE" "$OUT/neg.log" \
  || { echo "FAIL oracle negative did not fire"; tail -8 "$OUT/neg.log"; exit 1; }
build mut "-DG6LC_MUT_ICACHE_LATE_ATRANS"
"$OUT/mut/tb" > "$OUT/mut.log" 2>&1
grep -q "ICACHE_ATRANS_CADENCE" "$OUT/mut.log" \
  || { echo "FAIL mutation G6LC_MUT_ICACHE_LATE_ATRANS not caught"; tail -8 "$OUT/mut.log"; exit 1; }
set -e
grep "^STREAM_CADENCE\|^PASS" "$OUT/pos.log"
grep "^STREAM_CADENCE" "$OUT/mut.log"
echo "PASS run_icache_atrans_leaf (positive 2.0cy/win, oracle negative, late-atrans 3.0cy/win mutation caught)"
