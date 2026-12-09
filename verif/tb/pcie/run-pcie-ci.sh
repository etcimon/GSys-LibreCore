#!/bin/bash
# PCIe CI runner: cloned from the USB/net template. Icarus mandatory,
# one PASS tb_<name> line per bench.
set -u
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
FAILURES=0
run() {
  local name="$1"; shift
  local logf="$ROOT/build-platform/workspace/build/ci-tmp/${name}.log"
  mkdir -p "$ROOT/build-platform/workspace/build/ci-tmp"
  ivcompile -g2012 -o "$ROOT/build-platform/workspace/build/ci-tmp/${name}.vvp" "$@" 2>"$ROOT/build-platform/workspace/build/ci-tmp/${name}.compilelog" || { echo "FAIL ${name} compile"; FAILURES=$((FAILURES+1)); return; }
  ivrun "$ROOT/build-platform/workspace/build/ci-tmp/${name}.vvp" 2>&1 | tee "$logf"
  if grep -q "PASS ${name}" "$logf"; then
    echo "PASS ${name}"
  else
    echo "FAIL ${name} missing-pass"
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

run tb_g6lc_pcie_rc_subsystem "$ROOT/corev_apu/pcie/g6lc_pcie_rc_subsystem.sv" "$ROOT/corev_apu/pcie/g6lc_pcie_rc.sv" "$ROOT/corev_apu/pcie/g6lc_pcie_ep.sv" "$ROOT/corev_apu/pcie/g6lc_pcie_msi_irq.sv" "$ROOT/verif/tb/pcie/tb_g6lc_pcie_rc_subsystem.sv"

echo "PCIE-CI DONE"
exit $FAILURES
