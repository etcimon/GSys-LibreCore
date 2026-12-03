#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
# hyp8 RVFI leaf: wrong-path drop suppression, LR read-mask visibility, idle
# LSU non-pollution, and zero-latency store capture plus reused-transaction non-store mask suppression.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
cd "$ROOT"
if ! command -v verilator >/dev/null 2>&1; then echo "SKIP no verilator"; exit 0; fi
HYP="$ROOT/build-platform/workspace/hyp/hyp_redesign_core_8fo4"
APU="$ROOT/build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4"
[ -f "$APU/third_party/core/g6lc_rvfi.sv" ] || { echo "SKIP no hyp8 RVFI"; exit 0; }
OUT="${RVFI_N1N2_HYP8_OUT:-/tmp/g6lc-rvfi-n1n2-hyp8}"
mkdir -p "$OUT"
COMMON=(
  --cc --main --exe --timing --assert -Wno-fatal -Wno-TIMESCALEMOD -Wno-UNUSED
  -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-PINCONNECTEMPTY -Wno-CASEINCOMPLETE
  -Wno-UNOPTFLAT -Wno-DECLFILENAME -Werror-LATCH
  -I"$HYP/core/include"
  "$HYP/core/include/config_pkg.sv"
  "$HYP/core/include/build_config_pkg.sv"
  "$HYP/core/include/g6lc_hyp_pkg.sv"
  "$HYP/core/include/g6lc64_hyp8_config_pkg.sv"
  "$HYP/core/include/riscv_pkg.sv"
  "$HYP/core/include/g6lc_core_pkg.sv"
  "$APU/third_party/core/g6lc_rvfi.sv"
  "$ROOT/verif/tb/core/tb_g6lc_rvfi_n1n2_hyp8.sv"
)
build() {
  local name="$1"; shift
  verilator "${COMMON[@]}" "$@" --top-module tb_g6lc_rvfi_n1n2_hyp8 \
    -Mdir "$OUT/$name" -o tb >"$OUT/$name.build.log" 2>&1
  if [[ -n ${VERILATOR_MAKE_ROOT:-} ]]; then
    sed -i "s|^VERILATOR_ROOT = .*|VERILATOR_ROOT = $VERILATOR_MAKE_ROOT|" \
      "$OUT/$name/Vtb_g6lc_rvfi_n1n2_hyp8.mk"
  fi
  make -C "$OUT/$name" -f Vtb_g6lc_rvfi_n1n2_hyp8.mk -j"${RVFI_N1N2_HYP8_JOBS:-4}" \
    >>"$OUT/$name.build.log" 2>&1
}
run_fail() {
  set +e
  "$OUT/$1/tb" >"$OUT/$1.log" 2>&1
  set -e
  grep -q "$2" "$OUT/$1.log" || { echo "FAIL $1 did not report $2"; cat "$OUT/$1.log"; exit 1; }
}

run_fail_any() {
  set +e
  "$OUT/$1/tb" >"$OUT/$1.log" 2>&1
  set -e
  grep -Eq "$2" "$OUT/$1.log" || { echo "FAIL $1 did not report expected mutant evidence ($2)"; cat "$OUT/$1.log"; exit 1; }
}

build pos
"$OUT/pos/tb" | tee "$OUT/pos.log"
grep -q "^PASS tb_g6lc_rvfi_n1n2_hyp8" "$OUT/pos.log" || { echo "FAIL positive"; exit 1; }

build mut_drop_iti "+define+G6LC_MUT_RVFI_DROP_ITI"
run_fail mut_drop_iti "FAIL S1_DROP_SUPPRESSES_ITI"
build mut_no_lr_rmask "+define+G6LC_MUT_RVFI_NO_LR_RMASK"
run_fail mut_no_lr_rmask "FAIL S2_LR_RMASK_SET"

build mut_no_store_op_mask "+define+G6LC_MUT_RVFI_NO_STORE_OP_MASK"
run_fail_any mut_no_store_op_mask "FAIL S5_REUSED_NONSTORE_WMASK_ZERO|rvfi F14:"

echo "PASS run-rvfi-n1n2-hyp8 (positive plus three targeted mutants killed)"
