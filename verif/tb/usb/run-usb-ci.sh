#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
# Simulator resolution: native iverilog preferred; under WSL without a
# native binary, fall back to the Windows build through interop with path
# translation (the Windows executable cannot parse /mnt/ paths).
IV=iverilog
VVP=vvp
WSLX=0
if ! command -v iverilog >/dev/null 2>&1; then
  if grep -qi microsoft /proc/version 2>/dev/null && [ -x "/mnt/c/ProgramData/chocolatey/bin/iverilog.exe" ]; then
    IV="/mnt/c/ProgramData/chocolatey/bin/iverilog.exe"
    VVP="/mnt/c/ProgramData/chocolatey/bin/vvp.exe"
    WSLX=1
  fi
fi
ivcompile() {
  if [ "$WSLX" = 1 ]; then
    args=()
    for a in "$@"; do
      case "$a" in
        /*) args+=("$(wslpath -w "$a" 2>/dev/null || echo "$a")");;
        *) args+=("$a");;
      esac
    done
    "$IV" "${args[@]}"
  else
    "$IV" "$@"
  fi
}
ivrun() {
  if [ "$WSLX" = 1 ]; then
    "$VVP" "$(wslpath -w "$1" 2>/dev/null || echo "$1")"
  else
    "$VVP" "$1"
  fi
}
# output dir must be windows-accessible when the wsl-interop fallback is active
OUT="$ROOT/build-platform/workspace/build/g6lc-usb-ci"
mkdir -p "$OUT"
run() {
  local name="$1"; shift
  ivcompile -g2012 -o "$OUT/$name.vvp" "$@" || { echo "FAIL $name compile"; return 1; }
  ivrun "$OUT/$name.vvp" | tee "$OUT/$name.log"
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

run tb_g6lc_xhci "$ROOT/corev_apu/usb/g6lc_xhci.sv" "$ROOT/corev_apu/usb/g6lc_xhci_regs.sv" "$ROOT/corev_apu/usb/g6lc_xhci_ring_walk.sv" "$ROOT/corev_apu/usb/g6lc_xhci_cmd.sv" "$ROOT/corev_apu/usb/g6lc_xhci_slot.sv" "$ROOT/corev_apu/usb/g6lc_xhci_irq.sv" "$ROOT/corev_apu/usb/g6lc_xhci_portsc.sv" "$ROOT/corev_apu/usb/g6lc_usb2_link.sv" "$ROOT/verif/tb/usb/tb_g6lc_xhci.sv"

run tb_g6lc_usb_subsystem "$ROOT/corev_apu/usb/g6lc_usb_subsystem.sv" "$ROOT/corev_apu/usb/g6lc_xhci.sv" "$ROOT/corev_apu/usb/g6lc_xhci_regs.sv" "$ROOT/corev_apu/usb/g6lc_xhci_ring_walk.sv" "$ROOT/corev_apu/usb/g6lc_xhci_cmd.sv" "$ROOT/corev_apu/usb/g6lc_xhci_slot.sv" "$ROOT/corev_apu/usb/g6lc_xhci_irq.sv" "$ROOT/corev_apu/usb/g6lc_xhci_portsc.sv" "$ROOT/corev_apu/usb/g6lc_usb2_link.sv" "$ROOT/verif/tb/usb/tb_g6lc_usb_subsystem.sv"

# AXI attach composition: requires Verilator (g6lc_net_dma_axi uses
# `parameter type`, unsupported by Icarus). Gated on availability so the
# Icarus-only cohort still runs everywhere.
if command -v verilator >/dev/null 2>&1; then
  run_vlt tb_g6lc_usb_pcie_attach     "$ROOT/verif/tb/usb/g6lc_attach_axi_pkg.sv"     "$ROOT/corev_apu/src/g6lc_usb_pcie_attach.sv"     "$ROOT/corev_apu/net/g6lc_net_axi_slave32.sv"     "$ROOT/corev_apu/net/g6lc_net_dma_axi.sv"     "$ROOT/corev_apu/usb/g6lc_usb_subsystem.sv"     "$ROOT/corev_apu/usb/g6lc_xhci.sv"     "$ROOT/corev_apu/usb/g6lc_xhci_regs.sv"     "$ROOT/corev_apu/usb/g6lc_xhci_ring_walk.sv"     "$ROOT/corev_apu/usb/g6lc_xhci_cmd.sv"     "$ROOT/corev_apu/usb/g6lc_xhci_slot.sv"     "$ROOT/corev_apu/usb/g6lc_xhci_irq.sv"     "$ROOT/corev_apu/usb/g6lc_usb2_link.sv"     "$ROOT/corev_apu/usb/g6lc_usb_dma_adapt.sv"     "$ROOT/corev_apu/usb/g6lc_xhci_portsc.sv"     "$ROOT/corev_apu/pcie/g6lc_pcie_rc_subsystem.sv"     "$ROOT/corev_apu/pcie/g6lc_pcie_rc.sv"     "$ROOT/corev_apu/pcie/g6lc_pcie_ep.sv"     "$ROOT/corev_apu/pcie/g6lc_pcie_msi_irq.sv"     "$ROOT/verif/tb/usb/tb_g6lc_usb_pcie_attach.sv"
else
  echo "SKIP tb_g6lc_usb_pcie_attach (verilator not available)"
fi

echo "USB-CI DONE"
