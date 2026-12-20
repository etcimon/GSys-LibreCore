#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Vulkan front-end session test (g6lc_apu_vnfront + real
# objtab/cmdrec/cmdexec) — Verilator sim; VNFRONT_SYNTH=1 adds the
# yosys Enable=0/1 screens.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
export CVA6_REPO_DIR="$ROOT"
OUT="${APU_VNFRONT_OUT:-/tmp/g6lc-apu-vnfront}"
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
if ! command -v "$YOSYS" >/dev/null 2>&1 && [ -x /usr/local/bin/yosys ]; then
  YOSYS=/usr/local/bin/yosys
fi
rm -rf "$OUT"
mkdir -p "$OUT"
# GENUNNAMED does not exist before Verilator 5.016; gate the waiver.
# apu_exec.vlt waives the vendored FPnew lint noise (the session TB now
# composes the real ShaderCore).
VLTS=("$ROOT/verif/tb/apu/apu_axi.vlt"
      "$ROOT/verif/tb/apu/apu_exec.vlt")
vver="$("$VERILATOR" --version | grep -o '[0-9][0-9.]*' | head -1)"
if awk -v v="$vver" 'BEGIN{split(v,a,"."); exit !(a[1]>5||(a[1]==5&&a[2]>=16))}'; then
  VLTS+=("$ROOT/verif/tb/apu/apu_vn.vlt")
fi
if ! "$VERILATOR" --binary --timing --assert -Wall \
  -j "${APU_BUILD_JOBS:-$(nproc)}" \
  -Wno-TIMESCALEMOD -Wno-UNUSED -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
  -Wno-BLKSEQ \
  -Wno-SYNCASYNCNET -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY \
  "${VLTS[@]}" \
  -f "$ROOT/corev_apu/apu/Flist.apu_vnfront" \
  "$ROOT/verif/tb/apu/tb_apu_mp_mem.sv" \
  "$ROOT/verif/tb/apu/tb_g6lc_apu_vnfront.sv" \
  --top-module tb_g6lc_apu_vnfront \
  -Mdir "$OUT/sim" -o tb_g6lc_apu_vnfront \
  > "$OUT/build.log" 2>&1; then
  echo "VERILATOR BUILD FAILED"
  tail -n 80 "$OUT/build.log"
  exit 1
fi
echo "VERILATOR BUILD OK"
set +e
(cd "$ROOT/verif/tb/apu" && stdbuf -o0 -e0 "$OUT/sim/tb_g6lc_apu_vnfront") \
  > "$OUT/sim.log" 2>&1
rc=$?
set -e
echo "SIM rc=$rc"
cat "$OUT/sim.log"
if ! grep -q '^PASS tb_g6lc_apu_vnfront ' "$OUT/sim.log"; then
  echo "SIM FAILED"
  exit 1
fi
if [ "$rc" -ne 0 ]; then
  echo "SIM rc=$rc despite PASS"
  exit 1
fi
# §7b ObjPay-FULL arm: same TB with a 512-word ObjPay and the
# ue_sm5_payfull session (regenerate with
#   vn_golden.py --payfull-session ue_sm5_payfull 1 --paywords 512)
if ! "$VERILATOR" --binary --timing --assert -Wall \
  -j "${APU_BUILD_JOBS:-$(nproc)}" \
  -Wno-TIMESCALEMOD -Wno-UNUSED -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
  -Wno-BLKSEQ \
  -Wno-SYNCASYNCNET -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY \
  "${VLTS[@]}" \
  -f "$ROOT/corev_apu/apu/Flist.apu_vnfront" \
  "$ROOT/verif/tb/apu/tb_apu_mp_mem.sv" \
  "$ROOT/verif/tb/apu/tb_g6lc_apu_vnfront.sv" \
  --top-module tb_g6lc_apu_vnfront \
  -GObjPayWords=512 \
  -Mdir "$OUT/sim-payfull" -o tb_g6lc_apu_vnfront \
  > "$OUT/build-payfull.log" 2>&1; then
  echo "VERILATOR BUILD FAILED (payfull)"
  tail -n 80 "$OUT/build-payfull.log"
  exit 1
fi
echo "VERILATOR BUILD OK (payfull)"
set +e
(cd "$ROOT/verif/tb/apu" && stdbuf -o0 -e0 \
  "$OUT/sim-payfull/tb_g6lc_apu_vnfront" +ses=ue_sm5_payfull) \
  > "$OUT/sim-payfull.log" 2>&1
rc=$?
set -e
echo "SIM-PAYFULL rc=$rc"
cat "$OUT/sim-payfull.log"
if ! grep -q '^PASS tb_g6lc_apu_vnfront ' "$OUT/sim-payfull.log"; then
  echo "SIM-PAYFULL FAILED"
  exit 1
fi
if [ "$rc" -ne 0 ]; then
  echo "SIM-PAYFULL rc=$rc despite PASS"
  exit 1
fi
# §12.3 3d-d bind-FULL arm: bind-time ALLOC_HI exhaustion on type-1
# memory (regenerate with vn_golden.py --bindfull-session
# ue_sm5_bindfull 1).  Reuses the default-geometry sim binary.
set +e
(cd "$ROOT/verif/tb/apu" && stdbuf -o0 -e0 \
  "$OUT/sim/tb_g6lc_apu_vnfront" +ses=ue_sm5_bindfull) \
  > "$OUT/sim-bindfull.log" 2>&1
rc=$?
set -e
echo "SIM-BINDFULL rc=$rc"
cat "$OUT/sim-bindfull.log"
if ! grep -q '^PASS tb_g6lc_apu_vnfront ' "$OUT/sim-bindfull.log"; then
  echo "SIM-BINDFULL FAILED"
  exit 1
fi
if [ "$rc" -ne 0 ]; then
  echo "SIM-BINDFULL rc=$rc despite PASS"
  exit 1
fi
# W3.5 cb-arena arm: CbBufs=16 exhaustion replies OOM on the 17th
# vkAllocateCommandBuffers and a submit on the phantom handle replies
# VK_ERROR_UNKNOWN with no executor push (regenerate with
# vn_golden.py --cbfull-session ue_sm5_cbfull 1).  Reuses the
# default-geometry sim binary.
set +e
(cd "$ROOT/verif/tb/apu" && stdbuf -o0 -e0 \
  "$OUT/sim/tb_g6lc_apu_vnfront" +ses=ue_sm5_cbfull) \
  > "$OUT/sim-cbfull.log" 2>&1
rc=$?
set -e
echo "SIM-CBFULL rc=$rc"
cat "$OUT/sim-cbfull.log"
if ! grep -q '^PASS tb_g6lc_apu_vnfront ' "$OUT/sim-cbfull.log"; then
  echo "SIM-CBFULL FAILED"
  exit 1
fi
if [ "$rc" -ne 0 ]; then
  echo "SIM-CBFULL rc=$rc despite PASS"
  exit 1
fi
# §6 query arm A: vkGetQueryPoolResults on unpublished pools returns
# VK_NOT_READY / per-query availability=0 (regenerate with
#   vn_golden.py --qry-session ue_sm5_qry 1) plus the 32-bit/PARTIAL
# record-width arms and the validation arms (unknown flag bits and
# PARTIAL on a timestamp pool -> FEATURE_NOT_PRESENT).  Reuses the
# default-geometry sim binary.
set +e
(cd "$ROOT/verif/tb/apu" && stdbuf -o0 -e0 \
  "$OUT/sim/tb_g6lc_apu_vnfront" +ses=ue_sm5_qry) \
  > "$OUT/sim-qry.log" 2>&1
rc=$?
set -e
echo "SIM-QRY rc=$rc"
cat "$OUT/sim-qry.log"
if ! grep -q '^PASS tb_g6lc_apu_vnfront ' "$OUT/sim-qry.log"; then
  echo "SIM-QRY FAILED"
  exit 1
fi
if [ "$rc" -ne 0 ]; then
  echo "SIM-QRY rc=$rc despite PASS"
  exit 1
fi
# §6 query arm B: vkGetQueryPoolResults on POPULATED slots — a real
# command-buffer submit records vkCmdWriteTimestamp /
# vkCmd{Begin,End}Query for timestamp/occlusion/statistics pools, then
# GET reads the committed ObjPay slots back (regenerate with
#   vn_golden.py --qry2-session ue_sm5_qry2 1).  Reuses the
# default-geometry sim binary.
set +e
(cd "$ROOT/verif/tb/apu" && stdbuf -o0 -e0 \
  "$OUT/sim/tb_g6lc_apu_vnfront" +ses=ue_sm5_qry2) \
  > "$OUT/sim-qry2.log" 2>&1
rc=$?
set -e
echo "SIM-QRY2 rc=$rc"
cat "$OUT/sim-qry2.log"
if ! grep -q '^PASS tb_g6lc_apu_vnfront ' "$OUT/sim-qry2.log"; then
  echo "SIM-QRY2 FAILED"
  exit 1
fi
if [ "$rc" -ne 0 ]; then
  echo "SIM-QRY2 rc=$rc despite PASS"
  exit 1
fi
# vkCreateBufferView/vkDestroyBufferView arm: kind-9 ALLOC validation
# (bound extent, format, geometry, unbound) + kind-agnostic RETIRE
# destroy (regenerate with vn_golden.py --bvw-session ue_sm5_bvw 1).
# Reuses the default-geometry sim binary.
set +e
(cd "$ROOT/verif/tb/apu" && stdbuf -o0 -e0 \
  "$OUT/sim/tb_g6lc_apu_vnfront" +ses=ue_sm5_bvw) \
  > "$OUT/sim-bvw.log" 2>&1
rc=$?
set -e
echo "SIM-BVW rc=$rc"
cat "$OUT/sim-bvw.log"
if ! grep -q '^PASS tb_g6lc_apu_vnfront ' "$OUT/sim-bvw.log"; then
  echo "SIM-BVW FAILED"
  exit 1
fi
if [ "$rc" -ne 0 ]; then
  echo "SIM-BVW rc=$rc despite PASS"
  exit 1
fi
# DI-H2 variableDescriptorCount arm: BindingFlagsCreateInfo prefixes the
# layout pay with {bindingCount,pBindingFlags[]} (VARIABLE_DESCRIPTOR_
# COUNT_BIT on the highest-numbered binding), and
# VariableDescriptorCountAllocateInfo prefixes the alloc pay with
# {descriptorSetCount,pDescriptorCounts[]}.  Two sets sized by ACTUAL
# count (3,5 <= max 8) must shrink the record extent off max.  Regenerate
# with vn_golden.py --varcount-session ue_sm5_varcount 1.  Reuses the
# default-geometry sim binary.
set +e
(cd "$ROOT/verif/tb/apu" && stdbuf -o0 -e0 \
  "$OUT/sim/tb_g6lc_apu_vnfront" +ses=ue_sm5_varcount) \
  > "$OUT/sim-varcount.log" 2>&1
rc=$?
set -e
echo "SIM-VARCOUNT rc=$rc"
cat "$OUT/sim-varcount.log"
if ! grep -q '^PASS tb_g6lc_apu_vnfront ' "$OUT/sim-varcount.log"; then
  echo "SIM-VARCOUNT FAILED"
  exit 1
fi
if [ "$rc" -ne 0 ]; then
  echo "SIM-VARCOUNT rc=$rc despite PASS"
  exit 1
fi
# multiViewport/multi-scissor arm: StGpRd 47..60 static-array parse +
# gp_pay_w w71/w80..239 emit, aux[7]-gated 72/240-word ObjPay alloc/free.
# dyn (NULL arrays + dynamic state -> 72w/w71=0), stat4 + stat16 (static
# arrays -> 240w/w71={0,n,n}, stat16 exercises gp_stg_q>255), viewport-
# Count=17 refusal.  Regenerate with vn_golden.py --mvp-session
# ue_sm5_mvp 1.  Reuses the default-geometry sim binary.
set +e
(cd "$ROOT/verif/tb/apu" && stdbuf -o0 -e0 \
  "$OUT/sim/tb_g6lc_apu_vnfront" +ses=ue_sm5_mvp) \
  > "$OUT/sim-mvp.log" 2>&1
rc=$?
set -e
echo "SIM-MVP rc=$rc"
cat "$OUT/sim-mvp.log"
if ! grep -q '^PASS tb_g6lc_apu_vnfront ' "$OUT/sim-mvp.log"; then
  echo "SIM-MVP FAILED"
  exit 1
fi
if [ "$rc" -ne 0 ]; then
  echo "SIM-MVP rc=$rc despite PASS"
  exit 1
fi
if [ "${VNFRONT_SYNTH:-0}" != 1 ]; then
  exit 0
fi
# The staging memory is a backend SRAM macro; its 32,768-word
# behavioural model exceeds the slang unroll limit — screen the logic.
for en in 0 1; do
  cat > "$OUT/vnfront-synth$en.ys" <<EOF
read_slang -f $ROOT/corev_apu/apu/Flist.apu_vnfront --top g6lc_apu_vnfront_fixture -GEnable=$en$(if [ "$en" = 1 ]; then echo " -GPayStageWords=64"; fi)
hierarchy -top g6lc_apu_vnfront_fixture
flatten
proc
opt
memory_collect
check -assert
stat
$(if [ "${VNFRONT_SYNTH_PREONLY:-0}" != 1 ]; then
  echo "synth -top g6lc_apu_vnfront_fixture -noabc"
  echo "check -assert"
  echo "stat"
fi)
select -assert-none t:\$dlatch t:\$_DLATCH_*
EOF
  if ! "$YOSYS" -Q -T "$OUT/vnfront-synth$en.ys" > "$OUT/synth-$en.log" 2>&1; then
    echo "SYNTH FAILED Enable=$en"
    tail -n 40 "$OUT/synth-$en.log"
    exit 1
  fi
  echo "SYNTH OK Enable=$en"
done
# §7b small screen: exposes logic apart from the staging SRAM
cat > "$OUT/vnfront-synth-small.ys" <<EOF
read_slang -f $ROOT/corev_apu/apu/Flist.apu_vnfront --top g6lc_apu_vnfront_fixture -GEnable=1 -GFences=4 -GCbBufs=2 -GPayStageWords=64
hierarchy -top g6lc_apu_vnfront_fixture
flatten
proc
opt
memory_collect
check -assert
stat
synth -top g6lc_apu_vnfront_fixture -noabc
check -assert
stat
select -assert-none t:\$dlatch t:\$_DLATCH_*
EOF
if ! "$YOSYS" -Q -T "$OUT/vnfront-synth-small.ys" > "$OUT/synth-small.log" 2>&1; then
  echo "SYNTH FAILED Enable=1 Fences=4 CbBufs=2 PayStageWords=64"
  tail -n 40 "$OUT/synth-small.log"
  exit 1
fi
echo "SYNTH OK Enable=1 Fences=4 CbBufs=2 PayStageWords=64"
python3 - "$OUT" <<'PY'
import re, sys, pathlib
out = pathlib.Path(sys.argv[1])
for en in (0, 1):
    text = pathlib.Path(f"{out}/synth-{en}.log").read_text(errors="replace")
    stats = re.split(r"\d+\. Printing statistics\.", text)
    gate = stats[-1]
    cells = re.search(r"Number of cells:\s+(\d+)", gate) or \
            re.search(r"^\s+(\d+) cells\b", gate, re.M)
    ffs = sum(int(n) for n, _ in
              re.findall(r"^\s+(\d+)\s+(\$_DFF\w*)", gate, re.M))
    print(f"Enable={en}: cells={cells.group(1) if cells else '?'} "
          f"ffs={ffs}")
text = pathlib.Path(f"{out}/synth-small.log").read_text(errors="replace")
gate = re.split(r"\d+\. Printing statistics\.", text)[-1]
cells = re.search(r"Number of cells:\s+(\d+)", gate) or \
        re.search(r"^\s+(\d+) cells\b", gate, re.M)
ffs = sum(int(n) for n, _ in
          re.findall(r"^\s+(\d+)\s+(\$_DFF\w*)", gate, re.M))
print(f"Enable=1 small: cells={cells.group(1) if cells else '?'} "
      f"ffs={ffs}")
PY
