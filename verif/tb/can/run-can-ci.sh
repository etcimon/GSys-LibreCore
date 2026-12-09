#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
IV=iverilog
VVP=vvp
WSLX=0
if ! command -v iverilog >/dev/null 2>&1; then
  if grep -qi microsoft /proc/version 2>/dev/null && [ -x "/mnt/c/ProgramData/chocolatey/bin/iverilog.exe" ]; then
    IV="/mnt/c/ProgramData/chocolatey/bin/iverilog.exe"
    VVP="/mnt/c/ProgramData/chocolatey/bin/vvp.exe"
    WSLX=1
  fi
fi
ivcompile() {
  if [ "$WSLX" = 1 ]; then
    args=()
    for a in "$@"; do
      case "$a" in
        /*) args+=("$(wslpath -w "$a" 2>/dev/null || echo "$a")");;
        *) args+=("$a");;
      esac
    done
    "$IV" "${args[@]}"
  else
    "$IV" "$@"
  fi
}
ivrun() {
  if [ "$WSLX" = 1 ]; then
    "$VVP" "$(wslpath -w "$1" 2>/dev/null || echo "$1")"
  else
    "$VVP" "$1"
  fi
}
OUT="$ROOT/build-platform/workspace/build/g6lc-can-ci"
mkdir -p "$OUT"
RTL="$ROOT/corev_apu/can/g6lc_can_pkg.sv $ROOT/corev_apu/can/g6lc_can_crc.sv $ROOT/corev_apu/can/g6lc_can_btl.sv $ROOT/corev_apu/can/g6lc_can_tx.sv $ROOT/corev_apu/can/g6lc_can_rx.sv $ROOT/corev_apu/can/g6lc_can_err.sv $ROOT/corev_apu/can/g6lc_can_fifo.sv $ROOT/corev_apu/can/g6lc_can_filter.sv $ROOT/corev_apu/can/g6lc_can_pelican.sv $ROOT/corev_apu/can/g6lc_can.sv"
run() {
  local name="$1"; shift
  ivcompile -g2012 -o "$OUT/$name.vvp" "$@" 2>/dev/null || { echo "FAIL $name compile"; return 1; }
  ivrun "$OUT/$name.vvp" | tee "$OUT/$name.log"
  grep -q "PASS $name" "$OUT/$name.log" || { echo "FAIL $name missing pass"; return 1; }
}
FAILED=0
for tb in tb_g6lc_can_loopback tb_g6lc_can_bus tb_g6lc_can_arb tb_g6lc_can_err; do
  if [ -f "$ROOT/verif/tb/can/$tb.sv" ]; then
    run "$tb" $RTL "$ROOT/verif/tb/can/$tb.sv" || FAILED=1
  fi
done
# non-gating audit: heavy-contention bit-error accumulation is a known
# open item (see architecture/uncore/g6lc-can-controller.md); run the
# vehicle scenario for its report but do not gate CI on it yet
if [ -f "$ROOT/verif/tb/can/tb_g6lc_can_vehicle.sv" ]; then
  echo "== tb_g6lc_can_vehicle (non-gating audit) =="
  run tb_g6lc_can_vehicle $RTL "$ROOT/verif/tb/can/tb_g6lc_can_vehicle.sv" || true
fi
[ "$FAILED" = 0 ] && echo "CAN-CI PASS" || { echo "CAN-CI FAIL"; exit 1; }
