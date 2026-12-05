#!/usr/bin/env bash
# Build vgtop with pgo-v1 (53c5c0be6) verilator but BASE flags only (strip -f* fork flags)
# -> isolates fork-version effect from FORK_FLAGS effect.
set -euo pipefail
ROOT=/mnt/e/cva6
VHOME=/home/etcim/apu-vlt-pgo-v1
OUT=/home/etcim/apu-out/vgtop-noflags
export CVA6_REPO_DIR="$ROOT"
export VERILATOR="$VHOME/bin/verilator"
export VERILATOR_ROOT="$VHOME"
export APU_SIM_PGO=0 APU_BUILD_JOBS="${APU_BUILD_JOBS:-4}" APU_BUILD_CACHE=/home/etcim/apu-out/cache
cd "$ROOT/verif/tb/apu"
source "$ROOT/verif/tb/apu/local-verilator.sh"
apu_verilator_flags
# strip fork -f* flags, keep base policy flags
NF=(); for f in "${APU_VERILATOR_FLAGS[@]}"; do case "$f" in -f*) ;; *) NF+=("$f");; esac; done
APU_VERILATOR_FLAGS=("${NF[@]}")
echo "=== noflags: $VERILATOR ==="; "$VERILATOR" --version
echo "FLAGS:"; printf '%s\n' "${APU_VERILATOR_FLAGS[@]}"
VLTS=("$ROOT/verif/tb/apu/apu_axi.vlt" "$ROOT/verif/tb/apu/apu_exec.vlt")
vver="$("$VERILATOR" --version | grep -o '[0-9][0-9.]*' | head -1)"
if awk -v v="$vver" 'BEGIN{split(v,a,"."); exit !(a[1]>5||(a[1]==5&&a[2]>=16))}'; then
  VLTS+=("$ROOT/verif/tb/apu/apu_vn.vlt")
fi
mkdir -p "$OUT"
"$VERILATOR" --binary --timing --assert -Wall -j "$APU_BUILD_JOBS" \
  "${APU_VERILATOR_FLAGS[@]}" \
  -Wno-TIMESCALEMOD -Wno-UNUSED -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
  -Wno-BLKSEQ -Wno-SYNCASYNCNET -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY \
  "${VLTS[@]}" \
  -f "$ROOT/corev_apu/apu/Flist.apu_vgtop" \
  "$ROOT/verif/tb/apu/tb_apu_mp_mem.sv" \
  "$ROOT/verif/tb/apu/tb_g6lc_apu_vgtop.sv" \
  --top-module tb_g6lc_apu_vgtop \
  -Mdir "$OUT/sim" -o tb_g6lc_apu_vgtop \
  > "$OUT/build.log" 2>&1 || { echo "BUILD FAILED"; tail -40 "$OUT/build.log"; exit 1; }
echo "BUILD OK noflags -> $OUT/sim/tb_g6lc_apu_vgtop"
