#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
#
# Directed leaf runner for g6lc_axi_write_combiner:
#   1. Compile with strict -Wall -Werror-LATCH -Werror-UNOPTFLAT (zero warnings in DUT).
#   2. Positive run: 8x8B->64B burst, 3-line ping-pong rollover, subword merge,
#      decoupled AW/W, Dekker Store->Load AR fence drain, MMIO ordering.
#   3. +oracle_negative control: verifies burst-count assertion trips.
set -euo pipefail
ulimit -c 0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
OUT="${OUT_DIR:-${TMPDIR:-/tmp}/g6lc-axi-wc-leaf}"
mkdir -p "$OUT"

if [[ -n "${UNCORE_RTL:-}" ]]; then
  DUT="$ROOT/$UNCORE_RTL/src/g6lc_axi_write_combiner.sv"
elif [[ -f "$ROOT/corev_apu/src/g6lc_axi_write_combiner.sv" ]]; then
  DUT="$ROOT/corev_apu/src/g6lc_axi_write_combiner.sv"
else
  DUT="$ROOT/build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_axi_write_combiner.sv"
fi

VERILATOR="${VERILATOR:-verilator}"
if ! command -v "$VERILATOR" >/dev/null 2>&1; then
  echo "SKIP no verilator"
  exit 0
fi

"$VERILATOR" --binary --timing --threads 1 --assert -Wall -Wno-fatal -Werror-LATCH -Werror-UNOPTFLAT \
  -Wno-DECLFILENAME -Wno-TIMESCALEMOD \
  "$ROOT/vendor/pulp-platform/axi/src/axi_pkg.sv" \
  "$DUT" \
  "$ROOT/verif/tb/uncore/tb_g6lc_axi_write_combiner.sv" \
  --top-module tb_g6lc_axi_write_combiner \
  -Mdir "$OUT/build" -o wc_tb > "$OUT/build.log" 2>&1

if grep -E "%Error|%Warning.*src/g6lc_axi_write_combiner\.sv" "$OUT/build.log"; then
  echo "[axi-wc-leaf] FAIL clean-Wall check on g6lc_axi_write_combiner.sv"
  cat "$OUT/build.log"
  exit 1
fi

"$OUT/build/wc_tb" | tee "$OUT/pos.log"
grep -q "RTL_REVIEW_PASS tb_g6lc_axi_write_combiner" "$OUT/pos.log"

set +e
"$OUT/build/wc_tb" +oracle_negative > "$OUT/neg.log" 2>&1
set -e
grep -q "WC_COALESCE_FAIL" "$OUT/neg.log" || {
  echo "[axi-wc-leaf] FAIL +oracle_negative did not fire"
  cat "$OUT/neg.log"
  exit 1
}
echo "PASS run-axi-write-combiner (positive + oracle_negative)"
