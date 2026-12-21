#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# TP7 multi-core shader cluster (g6lc_apu_shcluster): ShaderCores=1/2/4
# directed bench — compute gx striping (vkCmdDispatch + vkCmdDispatchBase
# remainder), non-striped round-robin, unsupported ctype, Enable=0 quiet,
# and lockstep ObjPay FILL under injected op_req_ready_i backpressure.
# The cluster file is passed explicitly: it is intentionally absent from
# Flist.apu_shcore so single-core benches keep zero cluster logic.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
export CVA6_REPO_DIR="$ROOT"
OUT="${APU_SHCLUSTER_OUT:-/tmp/g6lc-apu-shcluster}"
VERILATOR="${VERILATOR:-verilator}"
if ! command -v "$VERILATOR" >/dev/null 2>&1 && \
   [ -x /opt/testharness/toolchains/verilator-v5.008/bin/verilator ]; then
  VERILATOR=/opt/testharness/toolchains/verilator-v5.008/bin/verilator
fi
rm -rf "$OUT"
mkdir -p "$OUT"
VLTS=("$ROOT/verif/tb/apu/apu_axi.vlt"
      "$ROOT/verif/tb/apu/apu_exec.vlt")
vver="$("$VERILATOR" --version | grep -o '[0-9][0-9.]*' | head -1)"
# GENUNNAMED does not exist before Verilator 5.016; gate the waiver.
if awk -v v="$vver" 'BEGIN{split(v,a,"."); exit !(a[1]>5||(a[1]==5&&a[2]>=16))}'; then
  VLTS+=("$ROOT/verif/tb/apu/apu_vn.vlt")
fi
if ! "$VERILATOR" --binary --timing --assert -Wall \
  -j "${APU_BUILD_JOBS:-$(nproc)}" \
  -Wno-TIMESCALEMOD -Wno-UNUSED -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
  -Wno-BLKSEQ -Wno-SYNCASYNCNET -Wno-DECLFILENAME \
  -Wno-PINCONNECTEMPTY \
  "${VLTS[@]}" \
  -f "$ROOT/corev_apu/apu/Flist.apu_shcore" \
  "$ROOT/corev_apu/apu/g6lc_apu_shcluster.sv" \
  "$ROOT/vendor/pulp-platform/tech_cells_generic/src/rtl/tc_sram.sv" \
  "$ROOT/verif/tb/apu/tb_g6lc_apu_shcluster.sv" \
  --top-module tb_g6lc_apu_shcluster \
  -Mdir "$OUT/sim" -o tb_g6lc_apu_shcluster \
  > "$OUT/build.log" 2>&1; then
  echo "VERILATOR BUILD FAILED"
  tail -n 80 "$OUT/build.log"
  exit 1
fi
echo "VERILATOR BUILD OK"
set +e
stdbuf -o0 -e0 "$OUT/sim/tb_g6lc_apu_shcluster" \
  +shv="$ROOT/verif/tb/apu/sh_vectors" > "$OUT/sim.log" 2>&1
rc=$?
set -e
echo "SIM rc=$rc"
cat "$OUT/sim.log"
if ! grep -q '^PASS tb_g6lc_apu_shcluster ' "$OUT/sim.log"; then
  echo "SIM FAILED"
  exit 1
fi
if [ "$rc" -ne 0 ]; then
  echo "SIM rc=$rc despite PASS"
  exit 1
fi
