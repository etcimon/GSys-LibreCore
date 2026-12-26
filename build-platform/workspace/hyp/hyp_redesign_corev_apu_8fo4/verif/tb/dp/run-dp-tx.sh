#!/usr/bin/env bash
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# Self-checking bench for the first-party VESA DisplayPort 1.2/1.4 SST
# transmitter under corev_apu/dp/: 8b/10b round-trip, scrambler sequence,
# AUX/link-training vs a DPCD sink, and the display_top end-to-end frame
# (MSA + BE/BS/VB-ID + bit-exact pixel recovery + scanout flip). Not a
# board PHY, not DSC, not MST.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
OUT="${DP_OUT:-/tmp/hyp8-g6lc-dp-tx}"
VERILATOR="${VERILATOR:-verilator}"
if ! command -v "$VERILATOR" >/dev/null 2>&1 && \
   [ -x /opt/testharness/toolchains/verilator-v5.008/bin/verilator ]; then
  VERILATOR=/opt/testharness/toolchains/verilator-v5.008/bin/verilator
fi
mkdir -p "$OUT"

VG_PKG="$ROOT/corev_apu/apu/include/g6lc_apu_vg_pkg.sv"
DP_PKG="$ROOT/corev_apu/dp/g6lc_dp_pkg.sv"
DP_RTL=(
  "$VG_PKG"
  "$DP_PKG"
  "$ROOT/corev_apu/dp/g6lc_dp_8b10b.sv"
  "$ROOT/corev_apu/dp/g6lc_dp_scrambler.sv"
  "$ROOT/corev_apu/dp/g6lc_dp_aux.sv"
  "$ROOT/corev_apu/dp/g6lc_dp_link_train.sv"
  "$ROOT/corev_apu/dp/g6lc_dp_stream.sv"
  "$ROOT/corev_apu/dp/g6lc_dp_display_top.sv"
  "$ROOT/corev_apu/hdmi/g6lc_hdmi_linebuf.sv"
  "$ROOT/corev_apu/hdmi/g6lc_hdmi_scanout.sv"
)

# ---- lint the composition top at both DpEn settings -----------------
for en in 0 1; do
  "$VERILATOR" --lint-only -Wall \
    -Wno-TIMESCALEMOD -Wno-WIDTHEXPAND -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
    "${DP_RTL[@]}" \
    --top-module g6lc_dp_display_top -GDpEn="1'b$en" \
    2>&1 | tee "$OUT/lint-dpen$en.log"
done

# ---- build + run the self-checking bench ---------------------------
"$VERILATOR" --binary --timing -Wno-fatal -Wall \
  -Wno-TIMESCALEMOD -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-UNUSEDSIGNAL \
  -Wno-PINCONNECTEMPTY \
  "${DP_RTL[@]}" \
  "$ROOT/corev_apu/pcie/g6lc_pcie_8b10b_dec.sv" \
  "$ROOT/verif/tb/dp/tb_g6lc_dp_tx.sv" \
  --top-module tb_g6lc_dp_tx \
  -Mdir "$OUT" -o tb_g6lc_dp_tx
( cd "$OUT" && ./tb_g6lc_dp_tx )
