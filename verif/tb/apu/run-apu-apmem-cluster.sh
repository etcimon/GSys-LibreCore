#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Seam-3 dual-channel bench for g6lc_apu_apmem_cluster: MC=1 vs MC=2
# throughput A/B plus directed ordering / burst / carve / flush checks.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
export CVA6_REPO_DIR="$ROOT"
OUT="${APU_APMEM_CLUSTER_OUT:-/tmp/g6lc-apu-apmem-cluster}"
VERILATOR="${VERILATOR:-verilator}"
if ! command -v "$VERILATOR" >/dev/null 2>&1 && \
   [ -x /opt/testharness/toolchains/verilator-v5.008/bin/verilator ]; then
  VERILATOR=/opt/testharness/toolchains/verilator-v5.008/bin/verilator
fi
rm -rf "$OUT"
mkdir -p "$OUT"
VLTS=("$ROOT/verif/tb/apu/apu_axi.vlt")
vver="$("$VERILATOR" --version | grep -o '[0-9][0-9.]*' | head -1)"
if awk -v v="$vver" 'BEGIN{split(v,a,"."); exit !(a[1]>5||(a[1]==5&&a[2]>=16))}'; then
  VLTS+=("$ROOT/verif/tb/apu/apu_vn.vlt")
fi
if ! "$VERILATOR" --binary --timing --assert -Wall \
  -Wno-TIMESCALEMOD -Wno-UNUSED -Wno-WIDTHEXPAND -Wno-BLKSEQ \
  -Wno-SYNCASYNCNET -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY -Wno-UNSIGNED \
  ${APU_APMEM_CLUSTER_VLFLAGS:-} \
  "${VLTS[@]}" \
  -f "$ROOT/corev_apu/apu/Flist.apu_apmem" \
  "$ROOT/verif/tb/apu/tb_g6lc_apu_apmem.sv" \
  "$ROOT/verif/tb/apu/tb_g6lc_apu_apmem_cluster.sv" \
  --top-module tb_g6lc_apu_apmem_cluster \
  -Mdir "$OUT/sim" -o tb_g6lc_apu_apmem_cluster \
  > "$OUT/build.log" 2>&1; then
  echo "VERILATOR BUILD FAILED"
  tail -n 80 "$OUT/build.log"
  exit 1
fi
echo "VERILATOR BUILD OK"
set +e
(cd "$ROOT/verif/tb/apu" && stdbuf -o0 -e0 "$OUT/sim/tb_g6lc_apu_apmem_cluster") \
  > "$OUT/sim.log" 2>&1
rc=$?
set -e
echo "SIM rc=$rc"
cat "$OUT/sim.log"
if ! grep -q '^PASS tb_g6lc_apu_apmem_cluster ' "$OUT/sim.log"; then
  echo "SIM FAILED"
  exit 1
fi
if [ "$rc" -ne 0 ]; then
  echo "SIM rc=$rc despite PASS"
  exit 1
fi
echo "APMEM_CLUSTER_SUMMARY_DONE"
