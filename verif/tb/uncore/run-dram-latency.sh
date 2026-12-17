#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
#
# Leaf runner for g6lc_tb_dram_latency (verif/tb/uncore/tb_g6lc_tb_dram_latency.sv):
# validates pipelined read/write deadline FIFOs at Latency=0 and Latency=80 (Depth=64)
# plus +oracle_negative fault-detection checks.
set -euo pipefail
ulimit -c 0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
OUT="${OUT_DIR:-${TMPDIR:-/tmp}/g6lc-dram-lat-leaf}"
mkdir -p "$OUT"

DUT="${DRAM_LAT_DUT:-$ROOT/corev_apu/tb/g6lc_tb_dram_latency.sv}"
VERILATOR="${VERILATOR:-verilator}"
if ! command -v "$VERILATOR" >/dev/null 2>&1; then
  echo "SKIP no verilator"
  exit 0
fi

for SPEC in "0|32" "80|64"; do
  LAT="${SPEC%%|*}"
  DEP="${SPEC#*|}"
  MDIR="$OUT/lat_${LAT}_d${DEP}"
  mkdir -p "$MDIR"
  "$VERILATOR" --binary --timing --threads 1 --assert -Wno-fatal -Werror-LATCH -Werror-UNOPTFLAT \
    -Wno-DECLFILENAME -Wno-UNUSED -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-TIMESCALEMOD \
    -I"$ROOT/vendor/pulp-platform/axi/include" \
    -GLATENCY="$LAT" -GDEPTH="$DEP" \
    "$ROOT/vendor/pulp-platform/axi/src/axi_pkg.sv" \
    "$ROOT/vendor/pulp-platform/axi/src/axi_intf.sv" \
    "$DUT" \
    "$ROOT/verif/tb/uncore/tb_g6lc_tb_dram_latency.sv" \
    --top-module tb_g6lc_tb_dram_latency -Mdir "$MDIR" -o sim > "$MDIR/build.log" 2>&1
  if [[ "$LAT" == "0" ]]; then
    SCENS=(0)
  else
    SCENS=(1 2 3 4)
  fi
  for SCEN in "${SCENS[@]}"; do
    "$MDIR/sim" +scenario="$SCEN" > "$MDIR/s${SCEN}.log" 2>&1
    grep -q "DRAM_LAT_PASS" "$MDIR/s${SCEN}.log" || {
      echo "[dram-lat-leaf] FAIL lat=$LAT scen=$SCEN"
      cat "$MDIR/s${SCEN}.log"
      exit 1
    }
  done
done
echo "PASS run-dram-latency (Latency=0/32 and Latency=80/64)"
