#!/usr/bin/env bash
# A/B build of tb_g6lc_apu_vgtop: previous (apu-vlt) vs improved (apu-vlt-pgo-v1)
# Explicit VERILATOR/VERILATOR_ROOT bypasses the content-addressed repo gate so
# the older 44063db83 home can verilate current RTL.  APU_SIM_PGO=0 keeps the
# generated sim un-PGO'd on BOTH arms so the delta is the Verilator toolchain
# (fork version + compiler PGO + fork codegen flags), not sim training.
# usage: build_vgtop_ab.sh <prev|improved>
set -euo pipefail
WHICH="$1"
ROOT=/mnt/e/cva6
case "$WHICH" in
  prev)     VHOME=/home/etcim/apu-vlt;        OUT=/home/etcim/apu-out/vgtop-prev ;;
  improved) VHOME=/home/etcim/apu-vlt-pgo-v1;  OUT=/home/etcim/apu-out/vgtop-impr ;;
  nofork)   VHOME=/home/etcim/apu-vlt-pgo-v1;  OUT=/home/etcim/apu-out/vgtop-nofork ;;
  *) echo "usage: $0 prev|improved|nofork"; exit 2 ;;
esac
export CVA6_REPO_DIR="$ROOT"
export VERILATOR="$VHOME/bin/verilator"
export VERILATOR_ROOT="$VHOME"
export APU_SIM_PGO=0
export APU_BUILD_JOBS="${APU_BUILD_JOBS:-4}"
export APU_BUILD_CACHE=/home/etcim/apu-out/cache
cd "$ROOT/verif/tb/apu"
source "$ROOT/verif/tb/apu/local-verilator.sh"
apu_verilator_flags
if [ "$WHICH" = nofork ]; then
  # Strip only the speculative fork passes; keep unroll + CXX_FLAGS + OPT_MAKEFLAGS.
  # Isolates FORK_FLAGS on the SAME 53c5c0be6 fork as 'improved'.
  _nf=(); for f in "${APU_VERILATOR_FLAGS[@]}"; do
    case "$f" in
      -fclock-skip-sink|-fdfg-peephole|-fdfg-peephole-*) ;;
      *) _nf+=("$f") ;;
    esac
  done
  APU_VERILATOR_FLAGS=("${_nf[@]}")
fi
echo "=== $WHICH: VERILATOR=$VERILATOR ROOT=$VERILATOR_ROOT ==="
"$VERILATOR" --version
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
  > "$OUT/build.log" 2>&1 || { echo "BUILD FAILED $WHICH"; tail -40 "$OUT/build.log"; exit 1; }
echo "BUILD OK $WHICH -> $OUT/sim/tb_g6lc_apu_vgtop"
