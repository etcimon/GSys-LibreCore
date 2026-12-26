#!/usr/bin/env bash
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# Raster engine (g6lc_apu_rast: CLEAR/DRAW, fixed-point edge walk,
# VS/FS waves through the ShaderCore work port, G1b) — Verilator sim;
# RAST_SYNTH=1 adds the yosys Enable=0/1 screens.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
export CVA6_REPO_DIR="$ROOT"
OUT="${APU_RAST_OUT:-/tmp/hyp8-g6lc-apu-rast}"
VERILATOR="${VERILATOR:-verilator}"
YOSYS="${YOSYS:-yosys}"
if ! command -v "$VERILATOR" >/dev/null 2>&1 && \
   [ -x /opt/testharness/toolchains/verilator-v5.008/bin/verilator ]; then
  VERILATOR=/opt/testharness/toolchains/verilator-v5.008/bin/verilator
fi
if ! command -v "$YOSYS" >/dev/null 2>&1; then
  if [ -x /opt/testharness/toolchains/yosys-g6lc/bin/yosys ]; then
    YOSYS=/opt/testharness/toolchains/yosys-g6lc/bin/yosys
  elif [ -x /opt/testharness/toolchains/formal/bin/yosys ]; then
    YOSYS=/opt/testharness/toolchains/formal/bin/yosys
  fi
fi
# Keep the single-topology and sweep builds on the same parameter set.
stream_flags() {
  local pipes=$1 ports=$2
  flags="-GRastPipes=$pipes -GMpPorts=$ports -GGeomFeEn=1 -GClearBurstBeats=8"
  flags+=" -GInterpFmaLanes=4 -GInterpPipeEn=1 -GRopFastEn=1 -GRopWcEn=1 -GScanQuadsPerClk=2"
  if [[ "${APU_RAST_STREAM:-0}" -ge 1 ]]; then
    flags+=" -GQuadPipeEn=1 -GInterpAheadEn=1 -GRopPipeEn=1"
  fi
  if [[ "${APU_RAST_STREAM:-0}" -ge 2 ]]; then
    flags+=" -GRopBlendEn=1 -GDepthPipeEn=1 -GTileRcacheEn=1"
    if (( pipes >= 2 )); then flags+=" -GBatPipeEn=1 -GPrimEarlyEn=1"; fi
    if (( pipes >= 4 )); then flags+=" -GTileFineEn=1 -GTileBufEn=1"; fi
  fi
}
if [[ -n ${APU_RAST_PIPES:-} ]]; then
  stream_flags "$APU_RAST_PIPES" "${APU_RAST_PORTS:-$APU_RAST_PIPES}"
  APU_RAST_GFLAGS=$flags
fi
# Scaling mode builds each topology once, then reuses it across spatial
# working sets. Keep the normal correctness runner and its log unchanged.
if [[ "${APU_RAST_SCALE:-0}" == 1 ]]; then
  sweep=$(mktemp -d "${TMPDIR:-/tmp}/apu-scale.XXXXXXXX")
  echo "Raster scaling logs: $sweep"
  declare -A baseline
  for pipes in 1 2 4 8; do
    out="$sweep/p$pipes"
    APU_RAST_SCALE=0 APU_RAST_PIPES=$pipes APU_RAST_PORTS=$pipes APU_RAST_OUT="$out" \
      APU_RAST_PLUSARGS=+scale_width=32 RAST_SYNTH=0 bash "$ROOT/verif/tb/apu/run-apu-rast.sh"
    for width in 32 64 128; do
      log="$out/sim.log"
      if (( width != 32 )); then
        log="$out/width-$width.log"
        "$out/sim/tb_g6lc_apu_rast" "+scale_width=$width" | tee "$log"
      fi
      grep -q '^PASS tb_g6lc_apu_rast spatial' "$log"
      cycles=$(awk -F'draw_cycles=' '/^SCALE / {print $2}' "$log")
      [[ $cycles =~ ^[1-9][0-9]*$ ]]
      if (( pipes == 1 )); then baseline[$width]=$cycles; fi
      awk -v w="$width" -v p="$pipes" -v b="${baseline[$width]}" -v c="$cycles" \
        'BEGIN {printf "width=%d pipes=%d cycles=%d speedup=%.3f efficiency=%.3f\n", w,p,c,b/c,b/c/p}' \
        | tee -a "$sweep/results.txt"
    done
  done
  exit 0
fi
mkdir -p "$OUT"
# The repository-compiler unroll policy (local-verilator.sh: 256 iterations,
# 131072 statements, exported for the device benches) must not reach this
# bench: it unrolls the testbench reference loops into one 344 MB C++
# translation unit that never finishes compiling on the remote builder.
# The DUT has no loop that needs the policy; with the compiler defaults the
# bench builds in minutes and prints the same PASS line.
unset VERILATOR_UNROLL_COUNT VERILATOR_UNROLL_STMTS VERILATOR_UNROLL_ROLL_NARROW
# The simulator-PGO launcher appends the same policy as command-line flags,
# so when a parent selected it this bench goes to the real compiler behind
# it (APU_REAL_VERILATOR, exported by apu_select_verilator).
if [ "$(basename "$VERILATOR")" = apu-verilator.sh ] && [ -n "${APU_REAL_VERILATOR:-}" ]; then
  VERILATOR="$APU_REAL_VERILATOR"
fi
# APU_RAST_GFLAGS: extra Verilator arguments for the bench build, used for
# parameter arms of the bench top (e.g. "-GVtxCacheEntries=256", the
# post-transform vertex-reuse on/off control of the TP5 perf leaf).
read -r -a GFLAGS <<< "${APU_RAST_GFLAGS:-}"
for g in "${GFLAGS[@]}"; do
  [[ "$g" =~ ^-G[A-Za-z_][A-Za-z0-9_]*=[0-9]+$ ]] || {
    echo "APU_RAST_GFLAGS accepts -GName=<integer> only: $g" >&2; exit 2; }
done
# GENUNNAMED does not exist before Verilator 5.016; gate the waiver.
VLTS=("$ROOT/verif/tb/apu/apu_axi.vlt"
      "$ROOT/verif/tb/apu/apu_exec.vlt")
vver="$("$VERILATOR" --version | grep -o '[0-9][0-9.]*' | head -1)"
if awk -v v="$vver" 'BEGIN{split(v,a,"."); exit !(a[1]>5||(a[1]==5&&a[2]>=16))}'; then
  VLTS+=("$ROOT/verif/tb/apu/apu_vn.vlt")
fi
mode=(--binary -j "${APU_BUILD_JOBS:-4}" -Mdir "$OUT/sim" -o tb_g6lc_apu_rast)
if [[ ${APU_RAST_LINT:-0} == 1 ]]; then mode=(--lint-only); fi
if ! "$VERILATOR" "${mode[@]}" --timing --assert -Wall \
  -Wno-TIMESCALEMOD -Wno-UNUSED -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
  -Wno-BLKSEQ -Wno-SYNCASYNCNET -Wno-DECLFILENAME \
  -Wno-PINCONNECTEMPTY \
  "${GFLAGS[@]}" \
  "${VLTS[@]}" \
  -f "$ROOT/corev_apu/apu/Flist.apu_rast" \
  "$ROOT/verif/tb/apu/tb_apu_mp_mem.sv" \
  "$ROOT/verif/tb/apu/tb_g6lc_apu_rast.sv" \
  --top-module tb_g6lc_apu_rast \
  > "$OUT/build.log" 2>&1; then
  echo "VERILATOR BUILD FAILED"
  tail -n 80 "$OUT/build.log"
  exit 1
fi
if [[ ${APU_RAST_LINT:-0} == 1 ]]; then echo 'Hyp8 raster lint PASS'; exit 0; fi
echo "VERILATOR BUILD OK"
set +e
(cd "$ROOT/verif/tb/apu" && stdbuf -o0 -e0 "$OUT/sim/tb_g6lc_apu_rast" \
  ${APU_RAST_PLUSARGS:-}) > "$OUT/sim.log" 2>&1
rc=$?
set -e
echo "SIM rc=$rc"
cat "$OUT/sim.log"
if ! grep -q '^PASS tb_g6lc_apu_rast ' "$OUT/sim.log"; then
  echo "SIM FAILED"
  exit 1
fi
if [ "$rc" -ne 0 ]; then
  echo "SIM rc=$rc despite PASS"
  exit 1
fi
if [ "${RAST_SYNTH:-0}" != 1 ]; then
  exit 0
fi
for en in 0 1; do
  yp="read_slang -f $ROOT/corev_apu/apu/Flist.apu_rast --top g6lc_apu_rast_fixture -GEnable=$en; hierarchy -top g6lc_apu_rast_fixture; flatten; proc; opt; memory_collect; check -assert; stat; synth -top g6lc_apu_rast_fixture -noabc; check -assert; stat; select -assert-none t:\$dlatch t:\$_DLATCH_*"
  if ! "$YOSYS" -Q -T -p "$yp" > "$OUT/synth-$en.log" 2>&1; then
    echo "SYNTH FAILED Enable=$en"
    tail -n 40 "$OUT/synth-$en.log"
    exit 1
  fi
  echo "SYNTH OK Enable=$en"
done
python3 - "$OUT" <<'PY'
import re, sys, pathlib
out = pathlib.Path(sys.argv[1])
for en in (0, 1):
    text = pathlib.Path(f"{out}/synth-{en}.log").read_text(errors="replace")
    stats = re.split(r"\d+\. Printing statistics\.", text)
    memblk = stats[1] if len(stats) > 2 else ""
    gate = stats[-1]
    mem = re.findall(r"^\s+(\d+)\s+(\$mem\S*)", memblk, re.M)
    mem_n = sum(int(n) for n, _ in mem)
    cells = re.search(r"Number of cells:\s+(\d+)", gate) or \
            re.search(r"^\s+(\d+) cells\b", gate, re.M)
    ffs = sum(int(n) for n, _ in
              re.findall(r"^\s+(\d+)\s+(\$_DFF\w*)", gate, re.M))
    probs = re.findall(r"Found and reported (\d+) problems\.", text)
    print(f"SYNTH Enable={en} cells={cells.group(1) if cells else '?'} "
          f"ffs={ffs} problems={','.join(probs) or '0'} latch=none "
          f"retained_mem={mem_n} "
          f"({';'.join(f'{n} {k}' for n, k in mem) or 'none'})")
print("RAST_SUMMARY_DONE")
PY
