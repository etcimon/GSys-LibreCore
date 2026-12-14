#!/usr/bin/env bash
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
OUT="${APU_PRIORITY_OUT:-${APU_BUILD_CACHE:-$HOME/.cache/librecore/apu}/priority}"
mkdir -p "$OUT"
name=tb_g6lc_apu_priority_activity
"${VERILATOR:-verilator}" --binary --assert --timing -j 1 -Wall \
  -Wno-UNUSED -Wno-TIMESCALEMOD --top-module "$name" \
  "$ROOT/corev_apu/apu/include/g6lc_apu_bitops_pkg.sv" \
  "$ROOT/verif/tb/apu/$name.sv" -Mdir "$OUT/sim" -o "$name"
"$OUT/sim/$name" | tee "$OUT/normal.log"
grep -q "^PASS $name checks=16388 " "$OUT/normal.log"
ulimit -c 0
if "$OUT/sim/$name" +mutate > "$OUT/mutant.log" 2>&1; then
  echo "missed invalidation was not detected" >&2
  exit 1
fi
grep -q 'priority mismatch actual=64 expected=0' "$OUT/mutant.log"
