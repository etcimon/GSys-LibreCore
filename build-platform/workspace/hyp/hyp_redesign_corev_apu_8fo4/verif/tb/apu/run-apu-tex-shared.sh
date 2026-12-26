#!/usr/bin/env bash
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# g6lc_apu_tex_shared directed bench: Wave-28 cluster-shared texture unit —
# Clients shader cores arbitrate for ONE g6lc_apu_tex_unit via a
# transaction-locked RR arbiter.  Pins bit-exact BC1..BC7 + RGBA8 decode,
# concurrent-request serialization with no cross-talk/deadlock, sibling
# inval_i cache coherence, owner-routed line fills, Enable=0 tie-off.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
export CVA6_REPO_DIR="$ROOT"
OUT="${APU_TEXSHARED_OUT:-${APU_BUILD_CACHE:-$HOME/.cache/librecore/hyp8-apu}/texshared}"
VERILATOR="${VERILATOR:-verilator}"
if ! command -v "$VERILATOR" >/dev/null 2>&1 && \
   [ -x /opt/testharness/toolchains/verilator-v5.008/bin/verilator ]; then
  VERILATOR=/opt/testharness/toolchains/verilator-v5.008/bin/verilator
fi
mkdir -p "$OUT"
"$VERILATOR" --binary --timing --assert -Wall \
  -j "${APU_BUILD_JOBS:-4}" \
  -Wno-TIMESCALEMOD -Wno-UNUSED -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
  -Wno-BLKSEQ -Wno-SYNCASYNCNET -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY \
  "$ROOT/corev_apu/apu/g6lc_apu_bc_dec.sv" \
  "$ROOT/corev_apu/apu/g6lc_apu_tex_unit.sv" \
  "$ROOT/corev_apu/apu/g6lc_apu_tex_shared.sv" \
  "$ROOT/verif/tb/apu/tb_g6lc_apu_tex_shared.sv" \
  --top-module tb_g6lc_apu_tex_shared \
  -Mdir "$OUT/sim" -o tb_g6lc_apu_tex_shared \
  > "$OUT/build.log" 2>&1 || { tail -n 60 "$OUT/build.log"; exit 1; }
set +e
( cd "$OUT/sim" && stdbuf -o0 -e0 ./tb_g6lc_apu_tex_shared ) \
  > "$OUT/sim.log" 2>&1
rc=$?
set -e
cat "$OUT/sim.log"
if ! grep -q '^PASS tb_g6lc_apu_tex_shared ' "$OUT/sim.log"; then
  echo "SIM FAILED"
  exit 1
fi
if [ "$rc" -ne 0 ]; then
  echo "SIM rc=$rc despite PASS"
  exit 1
fi
