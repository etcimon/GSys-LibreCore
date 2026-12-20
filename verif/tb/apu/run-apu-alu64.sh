#!/usr/bin/env bash
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# g6lc_apu_alu64 directed bench: 64-bit int + FP64 shader ALU unit.
# First simulation coverage for this Flist.apu_venus leaf (was lint-only).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
export CVA6_REPO_DIR="$ROOT"
source "$ROOT/verif/tb/apu/local-verilator.sh"
OUT="${APU_ALU64_OUT:-$APU_BUILD_CACHE/alu64}"
apu_select_verilator
mkdir -p "$OUT"
apu_record_verilator
"$VERILATOR" --binary --timing --assert -Wall -Wno-fatal -j "${APU_BUILD_JOBS:-4}" \
  "${APU_VERILATOR_FLAGS[@]}" \
  -Wno-TIMESCALEMOD -Wno-UNUSED -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
  -Wno-BLKSEQ -Wno-SYNCASYNCNET -Wno-DECLFILENAME \
  -Wno-PINCONNECTEMPTY \
  +incdir+"$ROOT/vendor/pulp-platform/common_cells/include" \
  "$ROOT/vendor/pulp-platform/common_cells/src/cf_math_pkg.sv" \
  "$ROOT/vendor/pulp-platform/common_cells/src/lzc.sv" \
  "$ROOT/core/cvfpu/src/fpnew_pkg.sv" \
  "$ROOT/core/cvfpu/src/fpnew_classifier.sv" \
  "$ROOT/core/cvfpu/src/fpnew_rounding.sv" \
  "$ROOT/core/cvfpu/src/fpnew_fma.sv" \
  "$ROOT/core/cvfpu/src/fpnew_divsqrt_multi.sv" \
  "$ROOT/core/cvfpu/src/fpnew_cast_multi.sv" \
  "$ROOT/core/cvfpu/src/fpu_div_sqrt_mvp/hdl/defs_div_sqrt_mvp.sv" \
  "$ROOT/core/cvfpu/src/fpu_div_sqrt_mvp/hdl/control_mvp.sv" \
  "$ROOT/core/cvfpu/src/fpu_div_sqrt_mvp/hdl/div_sqrt_top_mvp.sv" \
  "$ROOT/core/cvfpu/src/fpu_div_sqrt_mvp/hdl/iteration_div_sqrt_mvp.sv" \
  "$ROOT/core/cvfpu/src/fpu_div_sqrt_mvp/hdl/norm_div_sqrt_mvp.sv" \
  "$ROOT/core/cvfpu/src/fpu_div_sqrt_mvp/hdl/nrbd_nrsc_mvp.sv" \
  "$ROOT/core/cvfpu/src/fpu_div_sqrt_mvp/hdl/preprocess_mvp.sv" \
  "$ROOT/corev_apu/apu/g6lc_apu_alu64.sv" \
  "$ROOT/verif/tb/apu/tb_g6lc_apu_alu64.sv" \
  --top-module tb_g6lc_apu_alu64 \
  -Mdir "$OUT/sim" -o tb_g6lc_apu_alu64 \
  > "$OUT/build.log" 2>&1 || { tail -n 40 "$OUT/build.log"; exit 1; }
( cd "$OUT/sim" && ./tb_g6lc_apu_alu64 )
