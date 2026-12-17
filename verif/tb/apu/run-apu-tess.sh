#!/usr/bin/env bash
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# g6lc_apu_tess_unit directed bench: Vulkan tessellation primitive
# generator lifecycle + emission invariants (first sim coverage; the
# module was lint-only under Flist.apu_vgctl).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
export CVA6_REPO_DIR="$ROOT"
OUT="${APU_TESS_OUT:-${APU_BUILD_CACHE:-$HOME/.cache/librecore/apu}/tess}"
VERILATOR="${VERILATOR:-verilator}"
if ! command -v "$VERILATOR" >/dev/null 2>&1 && \
   [ -x /opt/testharness/toolchains/verilator-v5.008/bin/verilator ]; then
  VERILATOR=/opt/testharness/toolchains/verilator-v5.008/bin/verilator
fi
mkdir -p "$OUT"
"$VERILATOR" --binary --timing --assert -Wall \
  -Wno-TIMESCALEMOD -Wno-UNUSED -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
  -Wno-BLKSEQ -Wno-SYNCASYNCNET -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY \
  "$ROOT/corev_apu/apu/g6lc_apu_tess_unit.sv" \
  "$ROOT/verif/tb/apu/tb_g6lc_apu_tess_unit.sv" \
  --top-module tb_g6lc_apu_tess_unit \
  -Mdir "$OUT/sim" -o tb_g6lc_apu_tess_unit \
  > "$OUT/build.log" 2>&1 || { tail -n 40 "$OUT/build.log"; exit 1; }
set +e
( cd "$OUT/sim" && stdbuf -o0 -e0 ./tb_g6lc_apu_tess_unit ) \
  > "$OUT/sim.log" 2>&1
rc=$?
set -e
cat "$OUT/sim.log"
if ! grep -q '^PASS tb_g6lc_apu_tess_unit ' "$OUT/sim.log"; then
  echo "SIM FAILED"
  exit 1
fi
if [ "$rc" -ne 0 ]; then
  echo "SIM rc=$rc despite PASS"
  exit 1
fi
