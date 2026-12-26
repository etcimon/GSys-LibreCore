#!/usr/bin/env bash
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# g6lc_apu_tex_unit directed bench: quad-parallel anisotropic sampler +
# decode-on-miss BC1..BC7 cache — incl. the NR6/FP9 4-lane same-set 2-way
# thrash livelock regression, inval_i coherence, aniso tap clamp, Enable=0.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
export CVA6_REPO_DIR="$ROOT"
OUT="${APU_TEX_OUT:-${APU_BUILD_CACHE:-$HOME/.cache/librecore/hyp8-apu}/tex}"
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
  "$ROOT/verif/tb/apu/tb_g6lc_apu_tex_unit.sv" \
  --top-module tb_g6lc_apu_tex_unit \
  -Mdir "$OUT/sim" -o tb_g6lc_apu_tex_unit \
  > "$OUT/build.log" 2>&1 || { tail -n 40 "$OUT/build.log"; exit 1; }
set +e
( cd "$OUT/sim" && stdbuf -o0 -e0 ./tb_g6lc_apu_tex_unit ) \
  > "$OUT/sim.log" 2>&1
rc=$?
set -e
cat "$OUT/sim.log"
if ! grep -q '^PASS tb_g6lc_apu_tex_unit ' "$OUT/sim.log"; then
  echo "SIM FAILED"
  exit 1
fi
if [ "$rc" -ne 0 ]; then
  echo "SIM rc=$rc despite PASS"
  exit 1
fi
