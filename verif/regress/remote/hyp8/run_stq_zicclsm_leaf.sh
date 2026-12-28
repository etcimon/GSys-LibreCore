#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
#
# hyp8 store_buffer multi-beat Zicclsm store commit leaf (`RC5`):
#   1. positive (MC8): PASS tb_g6lc_stq_zicclsm_hyp8 wr_n=21, including RVFI
#      visibility of every speculative-queue accept and the S8/S9 dual-store
#      split/mismatch/plain ordered drain
#   2. +oracle_negative: fails STQ_ZICCLSM_COMMIT_DEADLOCK oracle_negative
#   3. -DG6LC_MUT_STQ_ZICCLSM_SINGLE_BEAT: with assertions fails the
#      "[Speculative Queue]" age-order check; with +verilator+noassert fails
#      the functional commit check
#   4. caller veto removed (!second_split -> 1'b1): fails STQ_SECOND_SPLIT
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
HYP="${HYP_CORE_DIR:-$ROOT/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core}"
OUT="${OUT_DIR:-${TMPDIR:-/tmp}/hyp8-stq-zicclsm}"
if ! command -v verilator >/dev/null 2>&1; then echo "SKIP no verilator"; exit 0; fi
mkdir -p "$OUT"
SRCS=(
  "$HYP/include/config_pkg.sv"
  "$HYP/include/build_config_pkg.sv"
  "$HYP/include/g6lc_hyp_pkg.sv"
  "$HYP/include/g6lc64_hyp8_mc_config_pkg.sv"
  "$HYP/include/riscv_pkg.sv"
  "$HYP/include/g6lc_core_pkg.sv"
  "$HYP/ooo/g6lc_ooo_pkg.sv"
  "$HYP/stb_insert.sv"
  "$HYP/stb_commit.sv"
  "$HYP/stb_drain.sv"
  "$HYP/stb_fwd.sv"
)
build() {
  verilator --binary --timing --assert -Wno-fatal -Wno-TIMESCALEMOD -Wno-UNUSED -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND \
    -Wno-PINCONNECTEMPTY -Wno-CASEINCOMPLETE -Wno-UNOPTFLAT -Wno-DECLFILENAME -Werror-LATCH \
    -DG6LC_FETCH_B -DG6LC_HYP8_MC -j 1 --threads 1 -I"$HYP/include" -I"$HYP/ooo" \
    "${SRCS[@]}" "${3:-$HYP/store_buffer.sv}" "$ROOT/verif/tb/core/tb_g6lc_stq_zicclsm_hyp8.sv" \
    --top-module tb_g6lc_stq_zicclsm_hyp8 -Mdir "$OUT/$1" -o tb ${2:-} > "$OUT/$1.build.log" 2>&1 \
    || { grep -m10 '%Error' "$OUT/$1.build.log" || tail -20 "$OUT/$1.build.log"; exit 1; }
}
expect_failure() {
  local log="$OUT/$1.log" marker="$2" rc=0
  shift 2
  timeout 30 "$@" > "$log" 2>&1 || rc=$?
  if (( rc == 0 || rc == 124 )) || ! grep -Fq "$marker" "$log"; then
    echo "FAIL expected $marker (rc=$rc)"; tail -8 "$log"; exit 1
  fi
}
ulimit -c 0
build pos
timeout 30 "$OUT/pos/tb" > "$OUT/pos.log" 2>&1 || { tail -8 "$OUT/pos.log"; exit 1; }
grep -Fx 'PASS tb_g6lc_stq_zicclsm_hyp8 wr_n=21' "$OUT/pos.log" || { echo 'FAIL positive'; tail -8 "$OUT/pos.log"; exit 1; }
expect_failure neg 'STQ_ZICCLSM_COMMIT_DEADLOCK oracle_negative' "$OUT/pos/tb" +oracle_negative
build mut -DG6LC_MUT_STQ_ZICCLSM_SINGLE_BEAT
expect_failure mut_assert 'Speculative Queue' "$OUT/mut/tb"
expect_failure mut 'STQ_ZICCLSM_COMMIT_LOST' "$OUT/mut/tb" +verilator+noassert

# Remove only the caller veto. The broad single-beat mutation fails before S8.
sed "s/!second_split &&/1'b1 \\&\\&/" "$HYP/store_buffer.sv" > "$OUT/miss.sv"
build miss '' "$OUT/miss.sv"
expect_failure miss 'STQ_SECOND_SPLIT ready=1 ready2=1' "$OUT/miss/tb"
echo 'PASS run_stq_zicclsm_leaf (positive, oracle negative, single-beat and second-split mutations caught)'
