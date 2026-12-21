#!/usr/bin/env bash
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# g6lc_apu_rt_unit directed bench: RT-H1 watertight Woop–Benthin–Wald
# ray-triangle intersector + RT-H2/H3 BVH2 closest-hit traversal engine.
# Loads the shared BVH2 memory image, fires all 32 golden rays (single-tri
# hit/miss/clip, the 16-ray shared-diagonal watertightness suite, 3-level
# BVH closest-hit, and the ray-flags/cull/TerminateOnFirstHit cases), and
# checks hit payload + perf_nodes/perf_tris bit-exactly, plus Enable=0
# tie-off.  Self-contained FP32 arithmetic -> no fpnew, standard suite.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
export CVA6_REPO_DIR="$ROOT"
source "$ROOT/verif/tb/apu/local-verilator.sh"
OUT="${APU_RT_OUT:-$APU_BUILD_CACHE/rt}"
apu_select_verilator
mkdir -p "$OUT"
apu_record_verilator
# Precompute the golden memory image + per-ray inputs/expected outputs
# (exact-Fraction IEEE-754 Woop/slab/BVH2 model).
python3 "$ROOT/verif/tb/apu/gen_rt_golden.py" "$OUT/rt_golden.svh" \
  > "$OUT/golden.log" 2>&1 || { cat "$OUT/golden.log"; exit 1; }
"$VERILATOR" --binary --timing --assert -Wall -Wno-fatal -j "${APU_BUILD_JOBS:-4}" \
  "${APU_VERILATOR_FLAGS[@]}" \
  -Wno-TIMESCALEMOD -Wno-UNUSED -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
  -Wno-BLKSEQ -Wno-SYNCASYNCNET -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY \
  +incdir+"$OUT" \
  "$ROOT/corev_apu/apu/g6lc_apu_rt_unit.sv" \
  "$ROOT/verif/tb/apu/tb_g6lc_apu_rt_unit.sv" \
  --top-module tb_g6lc_apu_rt_unit \
  -Mdir "$OUT/sim" -o tb_g6lc_apu_rt_unit \
  > "$OUT/build.log" 2>&1 || { tail -n 60 "$OUT/build.log"; exit 1; }
set +e
( cd "$OUT/sim" && stdbuf -o0 -e0 ./tb_g6lc_apu_rt_unit ) \
  > "$OUT/sim.log" 2>&1
rc=$?
set -e
cat "$OUT/sim.log"
if ! grep -q '^PASS tb_g6lc_apu_rt_unit ' "$OUT/sim.log"; then
  echo "SIM FAILED"
  exit 1
fi
if [ "$rc" -ne 0 ]; then
  echo "SIM rc=$rc despite PASS"
  exit 1
fi
