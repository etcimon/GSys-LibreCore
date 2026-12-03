#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
# hyp8 store_buffer/Zicclsm leaf: multi-beat equal-TID commit drain,
# commit+flush preservation, back-to-back commit pipelining, pend2 forwarding,
# and RVFI visibility of every speculative-queue accept. Mutation builds must
# fail their targeted checks.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
cd "$ROOT"
if ! command -v verilator >/dev/null 2>&1; then echo "SKIP no verilator"; exit 0; fi
HYP="$ROOT/build-platform/workspace/hyp/hyp_redesign_core_8fo4"
[ -f "$HYP/core/store_buffer.sv" ] || { echo "SKIP no hyp8 store_buffer"; exit 0; }
OUT="${STQ_ZICCLSM_HYP8_OUT:-/tmp/g6lc-stq-zicclsm-hyp8}"
mkdir -p "$OUT"
COMMON=(
  --binary --timing --assert -Wno-fatal -Wno-TIMESCALEMOD -Wno-UNUSED
  -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-PINCONNECTEMPTY -Wno-CASEINCOMPLETE
  -Wno-UNOPTFLAT -Wno-DECLFILENAME -Wno-LITENDIAN -Wno-VARHIDDEN -Wno-BLKSEQ
  -I"$HYP/core/include" -I"$HYP/third_party/vendor/pulp-platform/common_cells/include"
  "$HYP/core/include/config_pkg.sv"
  "$HYP/core/include/g6lc_hyp_pkg.sv"
  "$HYP/core/include/g6lc64_hyp8_config_pkg.sv"
  "$HYP/core/include/riscv_pkg.sv"
  "$HYP/core/include/g6lc_core_pkg.sv"
  "$HYP/core/ooo/g6lc_ooo_pkg.sv"
  "$HYP/core/include/build_config_pkg.sv"
  "$HYP/third_party/vendor/pulp-platform/common_cells/src/cf_math_pkg.sv"
  "$HYP/third_party/vendor/pulp-platform/common_cells/src/rr_arb_tree.sv"
  "$HYP/third_party/vendor/pulp-platform/common_cells/src/lzc.sv"
  "$HYP/core/stb_insert.sv"
  "$HYP/core/stb_commit.sv"
  "$HYP/core/stb_drain.sv"
  "$HYP/core/stb_fwd.sv"
  "$HYP/core/store_buffer.sv"
  "$ROOT/verif/tb/core/tb_g6lc_stq_zicclsm_hyp8.sv"
)
build() {
  local name="$1"; shift
  verilator "${COMMON[@]}" "$@" --top-module tb_g6lc_stq_zicclsm_hyp8 \
    -Mdir "$OUT/$name" -o tb > "$OUT/$name.build.log" 2>&1
}
run_fail() {
  # $1 built variant, $2 expected marker, optional plusargs in $3
  set +e
  "$OUT/$1/tb" ${3:-} > "$OUT/$1.log" 2>&1
  set -e
  grep -q "$2" "$OUT/$1.log" || { echo "FAIL $1 did not report $2"; cat "$OUT/$1.log"; exit 1; }
}

build pos
"$OUT/pos/tb" | tee "$OUT/pos.log"
grep -q "^PASS tb_g6lc_stq_zicclsm_hyp8" "$OUT/pos.log" || { echo "FAIL positive"; exit 1; }
run_fail pos "STQ_ZICCLSM_COMMIT_DEADLOCK oracle_negative" +oracle_negative

build mutsingle "+define+G6LC_MUT_STQ_ZICCLSM_SINGLE_BEAT"
run_fail mutsingle "Speculative Queue"
build mutb2b "+define+G6LC_MUT_STQ_NO_B2B_COMMIT"
run_fail mutb2b "STQ_B2B_COMMIT_STALL"
build mutpend2 "+define+G6LC_MUT_STQ_NO_PEND2_FWD"
run_fail mutpend2 "STQ_PEND2_FWD"
build mutrvfi "+define+G6LC_MUT_STQ_RVFI_BEAT1_OVERWRITE"
run_fail mutrvfi "STQ_RVFI_BEAT1_EMIT"
build mutflushvis "+define+G6LC_MUT_STQ_FLUSH_HIDES_ARRIVAL"
run_fail mutflushvis "STQ_FLUSH_HIDES_ARRIVAL"
build mutrvfiins "+define+G6LC_MUT_STQ_RVFI_INSERTION_ONLY"
run_fail mutrvfiins "STQ_FLUSH_COMPLETION_RVFI"

echo "PASS run-stq-zicclsm-hyp8 (positive, oracle negative, six targeted mutants killed)"
