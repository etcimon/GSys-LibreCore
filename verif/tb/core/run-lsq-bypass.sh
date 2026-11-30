#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
# lsu_bypass occupancy/count leaf (rfix131a wedge). Targets the DEPTH=4
# hyp8 build-tree variant whose `lsu_ready_o = (count_o < 4)`; the wedge
# showed lsu_rdy=0 i.e. count_o>=DEPTH and not draining.
#
# The DUT is the build-workspace lsu_bypass.sv (g6lc_cfg_t). Override the
# path with LSU_BYPASS_SV if the workspace moves. Stub config/core packages
# keep the unit under test free of the full config closure.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
cd "$ROOT"
if ! command -v verilator >/dev/null 2>&1; then echo "SKIP no verilator"; exit 0; fi

DUT="${LSU_BYPASS_SV:-$ROOT/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/lsu_bypass.sv}"
[ -f "$DUT" ] || { echo "SKIP no DUT at $DUT"; exit 0; }

OUT="${LSQ_BYPASS_OUT:-/tmp/g6lc-lsq-bypass}"
mkdir -p "$OUT"

SRCS=(
  "$ROOT/verif/tb/core/tb_g6lc_lsq_bypass_pkgs.sv"
  "$DUT"
  "$ROOT/verif/tb/core/tb_g6lc_lsq_bypass.sv"
)

build() {
  verilator --binary --timing --assert -Wno-fatal -Wno-TIMESCALEMOD -Wno-UNUSED \
    -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-PINCONNECTEMPTY -Wno-CASEINCOMPLETE \
    -Wno-UNOPTFLAT -Wno-DECLFILENAME -Wno-LITENDIAN \
    "${SRCS[@]}" --top-module tb_g6lc_lsq_bypass -Mdir "$OUT/$1" -o tb ${2:-} \
    > "$OUT/$1.build.log" 2>&1
}

build pos
"$OUT/pos/tb" | tee "$OUT/pos.log"
grep -q "^PASS tb_g6lc_lsq_bypass" "$OUT/pos.log" || { echo "FAIL positive"; exit 1; }
echo "PASS run-lsq-bypass (occupancy/count leaf)"
