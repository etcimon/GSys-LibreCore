#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
OUT="${TMPDIR:-/tmp}/g6lc-usb-ci"
mkdir -p "$OUT"
run() {
  local name="$1"; shift
  iverilog -g2012 -o "$OUT/$name.vvp" "$@" || { echo "FAIL $name compile"; return 1; }
  vvp "$OUT/$name.vvp" | tee "$OUT/$name.log"
  grep -q "PASS $name" "$OUT/$name.log" || { echo "FAIL $name missing pass"; return 1; }
}
run_vlt() {
  local name="$1"; shift
  local obj="$OUT/obj-$name"
  rm -rf "$obj"
  verilator --binary --timing -Wno-fatal --Mdir "$obj" "$@" --top-module "$name" >"$OUT/$name.buildlog" 2>&1 || { echo "FAIL $name verilator compile"; return 1; }
  "$obj/V$name" | tee "$OUT/$name.log"
  grep -q "PASS $name" "$OUT/$name.log" || { echo "FAIL $name missing pass"; return 1; }
}

# Primitive leaves: checksums and line coding.
run tb_g6lc_usb_crc5 "$ROOT/corev_apu/usb/g6lc_usb_crc5.sv" "$ROOT/verif/tb/usb/tb_g6lc_usb_crc5.sv"
run tb_g6lc_usb_crc16 "$ROOT/corev_apu/usb/g6lc_usb_crc16.sv" "$ROOT/verif/tb/usb/tb_g6lc_usb_crc16.sv"
run tb_g6lc_usb_crc32 "$ROOT/corev_apu/usb/g6lc_usb_crc32.sv" "$ROOT/verif/tb/usb/tb_g6lc_usb_crc32.sv"
run tb_g6lc_usb_nrzi "$ROOT/corev_apu/usb/g6lc_usb_nrzi.sv" "$ROOT/verif/tb/usb/tb_g6lc_usb_nrzi.sv"
run tb_g6lc_usb_8b10b "$ROOT/corev_apu/usb/g6lc_usb_8b10b_enc.sv" "$ROOT/corev_apu/usb/g6lc_usb_8b10b_dec.sv" "$ROOT/verif/tb/usb/tb_g6lc_usb_8b10b.sv"
run tb_g6lc_usb_128b132b "$ROOT/corev_apu/usb/g6lc_usb_128b132b_enc.sv" "$ROOT/corev_apu/usb/g6lc_usb_128b132b_dec.sv" "$ROOT/verif/tb/usb/tb_g6lc_usb_128b132b.sv"

# USB2 protocol leaves: packet engines and port link FSM.
run tb_g6lc_usb2_pkt_loopback "$ROOT/corev_apu/usb/g6lc_usb2_pkt_tx.sv" "$ROOT/corev_apu/usb/g6lc_usb2_pkt_rx.sv" "$ROOT/corev_apu/usb/g6lc_usb_nrzi.sv" "$ROOT/verif/tb/usb/tb_g6lc_usb2_pkt_loopback.sv"
run tb_g6lc_usb2_link "$ROOT/corev_apu/usb/g6lc_usb2_link.sv" "$ROOT/verif/tb/usb/tb_g6lc_usb2_link.sv"

run tb_g6lc_usb3_link "$ROOT/corev_apu/usb/g6lc_usb3_link.sv" "$ROOT/verif/tb/usb/tb_g6lc_usb3_link.sv"

run tb_g6lc_xhci_ring_walk "$ROOT/corev_apu/usb/g6lc_xhci_ring_walk.sv" "$ROOT/verif/tb/usb/tb_g6lc_xhci_ring_walk.sv"

run tb_g6lc_xhci_regs "$ROOT/corev_apu/usb/g6lc_xhci_regs.sv" "$ROOT/verif/tb/usb/tb_g6lc_xhci_regs.sv"

run tb_g6lc_xhci_core "$ROOT/corev_apu/usb/g6lc_xhci_ring_walk.sv" "$ROOT/corev_apu/usb/g6lc_xhci_cmd.sv" "$ROOT/corev_apu/usb/g6lc_xhci_slot.sv" "$ROOT/corev_apu/usb/g6lc_xhci_irq.sv" "$ROOT/corev_apu/usb/g6lc_xhci_xfer.sv" "$ROOT/corev_apu/usb/g6lc_xhci_portsc.sv" "$ROOT/verif/tb/usb/tb_g6lc_xhci_core.sv"

run tb_g6lc_usbd "$ROOT/corev_apu/usb/g6lc_usbd_regs.sv" "$ROOT/corev_apu/usb/g6lc_usbd_ep0.sv" "$ROOT/corev_apu/usb/g6lc_usbd_xfer.sv" "$ROOT/verif/tb/usb/tb_g6lc_usbd.sv"

echo "USB-CI DONE"
