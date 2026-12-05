#!/usr/bin/env bash
set -euo pipefail
ROOT=/mnt/e/cva6
cd "$ROOT/verif/tb/apu"
for tag in prev improved; do
  case "$tag" in
    prev)     VHOME=/home/etcim/apu-vlt ;;
    improved) VHOME=/home/etcim/apu-vlt-pgo-v1 ;;
  esac
  export VERILATOR="$VHOME/bin/verilator"
  export VERILATOR_ROOT="$VHOME"
  export APU_SIM_PGO=0 CVA6_REPO_DIR="$ROOT"
  source "$ROOT/verif/tb/apu/local-verilator.sh"
  apu_verilator_flags
  echo "===== $tag ====="
  "$VERILATOR" --version
  echo "flags:"; printf '  %s\n' "${APU_VERILATOR_FLAGS[@]}"
done
