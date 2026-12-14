#!/usr/bin/env bash
# Composition bench for g6lc_hdmi_display_top: AXI -> linebuf -> scanout ->
# TMDS with the virtio/simplefb scanout_t latch, VSync flip, flush event,
# and 32bpp->RGB565 packing. Not a board PHY, not 3D, not virtio-gpu.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
OUT="${HDMI_OUT:-/tmp/g6lc-hdmi-display-top}"
VERILATOR="${VERILATOR:-verilator}"
if ! command -v "$VERILATOR" >/dev/null 2>&1 && \
   [ -x /opt/testharness/toolchains/verilator-v5.008/bin/verilator ]; then
  VERILATOR=/opt/testharness/toolchains/verilator-v5.008/bin/verilator
fi
mkdir -p "$OUT"
"$VERILATOR" --binary --timing -Wno-fatal -Wall \
  -Wno-TIMESCALEMOD -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-UNUSEDSIGNAL \
  -Wno-PINCONNECTEMPTY \
  "$ROOT/corev_apu/apu/include/g6lc_apu_vg_pkg.sv" \
  "$ROOT/corev_apu/hdmi/g6lc_hdmi_display_top.sv" \
  "$ROOT/corev_apu/hdmi/g6lc_hdmi_linebuf.sv" \
  "$ROOT/corev_apu/hdmi/g6lc_hdmi_scanout.sv" \
  "$ROOT/corev_apu/hdmi/g6lc_hdmi_tmds.sv" \
  "$ROOT/verif/tb/hdmi/tb_g6lc_hdmi_display_top.sv" \
  --top-module tb_g6lc_hdmi_display_top \
  -Mdir "$OUT" -o tb_g6lc_hdmi_display_top
( cd "$OUT" && ./tb_g6lc_hdmi_display_top )
