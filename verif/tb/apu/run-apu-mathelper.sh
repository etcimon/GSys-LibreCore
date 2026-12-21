#!/usr/bin/env bash
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# g6lc_apu_mathelper directed bench: §8 VK_KHR_cooperative_matrix MatHelper
# MAC tile unit — 6 element modes (FP32, FP16+FP32, FP16+FP16, INT8, UINT8,
# INT8xUINT8) over a full 8x8x8 tile via the 1-cycle element read port,
# saturating/wrapping integer accumulate, fp16 subnormal widening, Enable=0
# tie-off, and perf_ops_o cumulative MAC counting.  Uses the repository
# Verilator (local-verilator.sh) because fpnew_fma runs DISTRIBUTED pipes.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
export CVA6_REPO_DIR="$ROOT"
source "$ROOT/verif/tb/apu/local-verilator.sh"
OUT="${APU_MATHELPER_OUT:-$APU_BUILD_CACHE/mathelper}"
apu_select_verilator
mkdir -p "$OUT"
apu_record_verilator
# Precompute the golden D[8][8] planes (bit-exact fp32 ffma + fp16/int
# models) — a runtime clocked-fpnew golden made --timing elaboration explode.
python3 "$ROOT/verif/tb/apu/gen_mathelper_golden.py" "$OUT/mathelper_golden.svh" \
  > "$OUT/golden.log" 2>&1 || { cat "$OUT/golden.log"; exit 1; }
"$VERILATOR" --binary --timing --assert -Wall -Wno-fatal -j "${APU_BUILD_JOBS:-4}" \
  "${APU_VERILATOR_FLAGS[@]}" \
  -Wno-TIMESCALEMOD -Wno-UNUSED -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
  -Wno-BLKSEQ -Wno-SYNCASYNCNET -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY \
  +incdir+"$OUT" \
  +incdir+"$ROOT/vendor/pulp-platform/common_cells/include" \
  "$ROOT/vendor/pulp-platform/common_cells/src/cf_math_pkg.sv" \
  "$ROOT/vendor/pulp-platform/common_cells/src/lzc.sv" \
  "$ROOT/vendor/pulp-platform/common_cells/src/rr_arb_tree.sv" \
  "$ROOT/core/cvfpu/src/fpnew_pkg.sv" \
  "$ROOT/core/cvfpu/src/fpnew_classifier.sv" \
  "$ROOT/core/cvfpu/src/fpnew_rounding.sv" \
  "$ROOT/core/cvfpu/src/fpnew_fma.sv" \
  "$ROOT/corev_apu/apu/g6lc_apu_mathelper.sv" \
  "$ROOT/verif/tb/apu/tb_g6lc_apu_mathelper.sv" \
  --top-module tb_g6lc_apu_mathelper \
  -Mdir "$OUT/sim" -o tb_g6lc_apu_mathelper \
  > "$OUT/build.log" 2>&1 || { tail -n 60 "$OUT/build.log"; exit 1; }
set +e
( cd "$OUT/sim" && stdbuf -o0 -e0 ./tb_g6lc_apu_mathelper ) \
  > "$OUT/sim.log" 2>&1
rc=$?
set -e
cat "$OUT/sim.log"
if ! grep -q '^PASS tb_g6lc_apu_mathelper ' "$OUT/sim.log"; then
  echo "SIM FAILED"
  exit 1
fi
if [ "$rc" -ne 0 ]; then
  echo "SIM rc=$rc despite PASS"
  exit 1
fi
