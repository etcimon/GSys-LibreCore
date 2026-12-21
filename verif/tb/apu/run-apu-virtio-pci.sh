#!/usr/bin/env bash
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# g6lc_apu_virtio_pci directed bench: VirtIO 1.2 Modern PCIe Type-0
# transport + display scanout bridge.  Walks PCIe enumeration + the linked
# virtio capability list, negotiates VIRTIO_F_VERSION_1 + the virtio-gpu
# feature set, programs both virtqueues, exercises doorbell notify +
# used-buffer INTx & MSI-X interrupts, the scanout telemetry bridge and the
# VirtIO 1.2 device-reset handshake, plus Enable=0 tie-off.  Self-contained
# (register file + event logic, no fpnew) -> standard suite.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
export CVA6_REPO_DIR="$ROOT"
source "$ROOT/verif/tb/apu/local-verilator.sh"
OUT="${APU_VIRTIOPCI_OUT:-$APU_BUILD_CACHE/virtio-pci}"
apu_select_verilator
mkdir -p "$OUT"
apu_record_verilator
"$VERILATOR" --binary --timing --assert -Wall -Wno-fatal -j "${APU_BUILD_JOBS:-4}" \
  "${APU_VERILATOR_FLAGS[@]}" \
  -Wno-TIMESCALEMOD -Wno-UNUSED -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
  -Wno-BLKSEQ -Wno-SYNCASYNCNET -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY \
  -Wno-INITIALDLY -Wno-MULTIDRIVEN \
  "$ROOT/core/include/config_pkg.sv" \
  "$ROOT/corev_apu/include/g6lc_apu_cfg_pkg.sv" \
  "$ROOT/corev_apu/apu/include/g6lc_apu_vg_pkg.sv" \
  "$ROOT/corev_apu/apu/include/g6lc_apu_pkg.sv" \
  "$ROOT/corev_apu/apu/g6lc_apu_virtio_pci.sv" \
  "$ROOT/verif/tb/apu/tb_g6lc_apu_virtio_pci.sv" \
  --top-module tb_g6lc_apu_virtio_pci \
  -Mdir "$OUT/sim" -o tb_g6lc_apu_virtio_pci \
  > "$OUT/build.log" 2>&1 || { tail -n 60 "$OUT/build.log"; exit 1; }
set +e
( cd "$OUT/sim" && stdbuf -o0 -e0 ./tb_g6lc_apu_virtio_pci ) \
  > "$OUT/sim.log" 2>&1
rc=$?
set -e
cat "$OUT/sim.log"
if ! grep -q '^PASS tb_g6lc_apu_virtio_pci ' "$OUT/sim.log"; then
  echo "SIM FAILED"
  exit 1
fi
if [ "$rc" -ne 0 ]; then
  echo "SIM rc=$rc despite PASS"
  exit 1
fi
