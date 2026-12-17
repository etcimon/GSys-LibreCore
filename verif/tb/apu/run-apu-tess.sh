#!/usr/bin/env bash
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# g6lc_apu_tess_unit directed bench: Vulkan tessellation primitive
# generator lifecycle + emission invariants (first sim coverage; the
# module was lint-only under Flist.apu_vgctl).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
export CVA6_REPO_DIR="$ROOT"
source "$ROOT/verif/tb/apu/local-verilator.sh"
OUT="${APU_TESS_OUT:-$APU_BUILD_CACHE/tess}"
apu_select_verilator
mkdir -p "$OUT"
apu_record_verilator
"$VERILATOR" --binary --timing --assert -Wall -Wno-fatal -j "${APU_BUILD_JOBS:-4}" \
  "${APU_VERILATOR_FLAGS[@]}" \
  -Wno-TIMESCALEMOD -Wno-UNUSED -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
  -Wno-BLKSEQ -Wno-SYNCASYNCNET -Wno-DECLFILENAME \
  -Wno-PINCONNECTEMPTY \
  "$ROOT/corev_apu/apu/g6lc_apu_tess_unit.sv" \
  "$ROOT/verif/tb/apu/tb_g6lc_apu_tess_unit.sv" \
  --top-module tb_g6lc_apu_tess_unit \
  -Mdir "$OUT/sim" -o tb_g6lc_apu_tess_unit \
  > "$OUT/build.log" 2>&1 || { tail -n 40 "$OUT/build.log"; exit 1; }
( cd "$OUT/sim" && ./tb_g6lc_apu_tess_unit )
