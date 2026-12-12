#!/usr/bin/env bash
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
set -euo pipefail
tb=$(cd "$(dirname "$0")" && pwd)
out=${APU_TILE_OUT:?set APU_TILE_OUT to a fresh output directory}
mkdir -p "$out"
cd "$out"
rustc --edition=2021 "$tb/tile_ref.rs" -o tile_ref
./tile_ref > tile.vec
"${VERILATOR:-verilator}" --binary --timing -j 2 --top-module tb_g6lc_apu_tile_buf \
  "$tb/../../../corev_apu/apu/g6lc_apu_tile_buf.sv" "$tb/tb_g6lc_apu_tile_buf.sv"
obj_dir/Vtb_g6lc_apu_tile_buf
