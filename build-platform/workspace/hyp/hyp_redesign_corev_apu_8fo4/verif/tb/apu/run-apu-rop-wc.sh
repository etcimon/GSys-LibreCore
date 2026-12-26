#!/usr/bin/env bash
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# g6lc_apu_rop_wc directed bench: Track-NR4-WC / FP10-A output-merge pixel
# write-combiner & NR1 burst coalescer (specs/architecture/
# performance-area-scalability.md §16.2/§16.4 on the §14.1 apu_mp burst
# port).  Byte-addressable apmem slave model + golden pixel-order memory;
# proves same-beat merge, overdraw later-wins, consecutive-beat NR1 burst
# coalescing, discontinuity/64B-line/dom flush boundaries, error
# propagation and Enable=0 tie-off.  No fpnew / no golden generator ->
# standard suite.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
export CVA6_REPO_DIR="$ROOT"
APU_BUILD_CACHE="${APU_BUILD_CACHE:-${TMPDIR:-/tmp}/hyp8-apu}"
OUT="${APU_ROPWC_OUT:-$APU_BUILD_CACHE/rop-wc}"
VERILATOR="${VERILATOR:-verilator}"
mkdir -p "$OUT"
"$VERILATOR" --version > "$OUT/verilator.version"
"$VERILATOR" --binary --timing --assert -Wall -Wno-fatal -j "${APU_BUILD_JOBS:-4}" \
  -Wno-TIMESCALEMOD -Wno-UNUSED -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
  -Wno-BLKSEQ -Wno-SYNCASYNCNET -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY \
  "$ROOT/corev_apu/apu/include/g6lc_apu_mp_pkg.sv" \
  "$ROOT/corev_apu/apu/g6lc_apu_rop_wc.sv" \
  "$ROOT/verif/tb/apu/tb_g6lc_apu_rop_wc.sv" \
  --top-module tb_g6lc_apu_rop_wc \
  -Mdir "$OUT/sim" -o tb_g6lc_apu_rop_wc \
  > "$OUT/build.log" 2>&1 || { tail -n 60 "$OUT/build.log"; exit 1; }
set +e
( cd "$OUT/sim" && stdbuf -o0 -e0 ./tb_g6lc_apu_rop_wc ) \
  > "$OUT/sim.log" 2>&1
rc=$?
set -e
cat "$OUT/sim.log"
if ! grep -q '^PASS tb_g6lc_apu_rop_wc ' "$OUT/sim.log"; then
  echo "SIM FAILED"
  exit 1
fi
if [ "$rc" -ne 0 ]; then
  echo "SIM rc=$rc despite PASS"
  exit 1
fi
