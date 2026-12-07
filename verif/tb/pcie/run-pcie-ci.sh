#!/bin/bash
# PCIe CI runner: cloned from the USB/net template. Icarus mandatory,
# one PASS tb_<name> line per bench.
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
FAILURES=0
run() {
  local name="$1"; shift
  local out
  out=$(iverilog -g2012 -o "/tmp/${name}.vvp" "$@" 2>/dev/null && timeout 60 vvp "/tmp/${name}.vvp" 2>&1 | grep -E "^(PASS|FAIL)")
  if [ "$out" = "PASS ${name}" ]; then
    echo "PASS ${name}"
  else
    echo "FAIL ${name}: ${out}"
    FAILURES=$((FAILURES+1))
  fi
}

run tb_g6lc_pcie_crc "$ROOT/corev_apu/pcie/g6lc_pcie_crc16.sv" "$ROOT/corev_apu/pcie/g6lc_pcie_lcrc32.sv" "$ROOT/verif/tb/pcie/tb_g6lc_pcie_crc.sv"
run tb_g6lc_pcie_8b10b "$ROOT/corev_apu/pcie/g6lc_pcie_8b10b_enc.sv" "$ROOT/corev_apu/pcie/g6lc_pcie_8b10b_dec.sv" "$ROOT/verif/tb/pcie/tb_g6lc_pcie_8b10b.sv"
run tb_g6lc_pcie_coding "$ROOT/corev_apu/pcie/g6lc_pcie_scrambler.sv" "$ROOT/corev_apu/pcie/g6lc_pcie_128b130b_enc.sv" "$ROOT/corev_apu/pcie/g6lc_pcie_128b130b_dec.sv" "$ROOT/verif/tb/pcie/tb_g6lc_pcie_coding.sv"

run tb_g6lc_pcie_link "$ROOT/corev_apu/pcie/g6lc_pcie_dll_tx.sv" "$ROOT/corev_apu/pcie/g6lc_pcie_dll_rx.sv" "$ROOT/corev_apu/pcie/g6lc_pcie_replay.sv" "$ROOT/corev_apu/pcie/g6lc_pcie_ltssm.sv" "$ROOT/corev_apu/pcie/g6lc_pcie_lane_mux.sv" "$ROOT/verif/tb/pcie/tb_g6lc_pcie_link.sv"

run tb_g6lc_pcie_tlp "$ROOT/corev_apu/pcie/g6lc_pcie_tlp_tx.sv" "$ROOT/corev_apu/pcie/g6lc_pcie_tlp_rx.sv" "$ROOT/corev_apu/pcie/g6lc_pcie_cpl_mgmt.sv" "$ROOT/corev_apu/pcie/g6lc_pcie_cfg_space.sv" "$ROOT/verif/tb/pcie/tb_g6lc_pcie_tlp.sv"

run tb_g6lc_pcie_loopback "$ROOT/corev_apu/pcie/g6lc_pcie_rc.sv" "$ROOT/corev_apu/pcie/g6lc_pcie_ep.sv" "$ROOT/verif/tb/pcie/tb_g6lc_pcie_loopback.sv"

run tb_g6lc_pcie_roles "$ROOT/corev_apu/pcie/g6lc_pcie_axi_host.sv" "$ROOT/corev_apu/pcie/g6lc_pcie_rc.sv" "$ROOT/corev_apu/pcie/g6lc_pcie_ep.sv" "$ROOT/corev_apu/pcie/g6lc_pcie_msi_irq.sv" "$ROOT/verif/tb/pcie/tb_g6lc_pcie_roles.sv"

echo "PCIE-CI DONE"
exit $FAILURES
