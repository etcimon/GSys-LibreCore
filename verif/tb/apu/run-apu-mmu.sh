#!/usr/bin/env bash
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# g6lc_apu_mmu directed bench: Track-M2 GPU-VM MMU — 2-level 4 KiB
# page-table walker + 2-way set-associative TLB with ASID tagging,
# permission re-check on hit, sparse zero-page residency, and
# level-sensitive invalidation.  Self-contained page-table image built in
# the bench; flat physical-memory model serves the ready/valid PTW port.
# No fpnew / no golden generator -> standard suite.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
export CVA6_REPO_DIR="$ROOT"
source "$ROOT/verif/tb/apu/local-verilator.sh"
OUT="${APU_MMU_OUT:-$APU_BUILD_CACHE/mmu}"
apu_select_verilator
mkdir -p "$OUT"
apu_record_verilator
"$VERILATOR" --binary --timing --assert -Wall -Wno-fatal -j "${APU_BUILD_JOBS:-4}" \
  "${APU_VERILATOR_FLAGS[@]}" \
  -Wno-TIMESCALEMOD -Wno-UNUSED -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
  -Wno-BLKSEQ -Wno-SYNCASYNCNET -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY \
  "$ROOT/corev_apu/apu/g6lc_apu_mmu.sv" \
  "$ROOT/verif/tb/apu/tb_g6lc_apu_mmu.sv" \
  --top-module tb_g6lc_apu_mmu \
  -Mdir "$OUT/sim" -o tb_g6lc_apu_mmu \
  > "$OUT/build.log" 2>&1 || { tail -n 60 "$OUT/build.log"; exit 1; }
set +e
( cd "$OUT/sim" && stdbuf -o0 -e0 ./tb_g6lc_apu_mmu ) \
  > "$OUT/sim.log" 2>&1
rc=$?
set -e
cat "$OUT/sim.log"
if ! grep -q '^PASS tb_g6lc_apu_mmu ' "$OUT/sim.log"; then
  echo "SIM FAILED"
  exit 1
fi
if [ "$rc" -ne 0 ]; then
  echo "SIM rc=$rc despite PASS"
  exit 1
fi
