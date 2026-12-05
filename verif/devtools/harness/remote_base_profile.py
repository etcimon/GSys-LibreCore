#!/usr/bin/env python3
"""Push latest APU tuning files to /opt/testharness/runs/apu-opt-ab/source and run baseline build+profile+sentinel."""
import sys, shlex
from pathlib import Path

ROOT = Path("/mnt/e/cva6")
sys.path.insert(0, str(ROOT / "verif/regress/remote"))
import testharness_proxy as tp

rem = tp.Remote("ovh_calltorch")
rem.start_master()

RUNDIR = "/opt/testharness/runs/apu-opt-ab"
SRC = f"{RUNDIR}/source"

# Clone newest complete apu-leaf snapshot on remote
clone_cmd = (
    "for d in $(ls -1dt /opt/testharness/runs/apu-leaf-*/source); do "
    "  if [ -f \"$d/corev_apu/apu/Flist.apu_vgtop\" ] && [ -f \"$d/verif/tb/apu/vn_vectors/ue_cpos_xfer_big_1.hex\" ]; then "
    "    echo \"GOOD SNAPSHOT: $d\"; "
    "    rm -rf /opt/testharness/runs/apu-opt-ab/source; "
    "    cp -al \"$d\" /opt/testharness/runs/apu-opt-ab/source; "
    "    break; "
    "  fi; "
    "done; "
    "test -f /opt/testharness/runs/apu-opt-ab/source/corev_apu/apu/Flist.apu_vgtop"
)
rem.run(clone_cmd)

# Push any modified tuning/policy files cleanly (unlink first because source was cp -al hardlinked!)
push_files = [
    "verif/regress/remote/apu_vgsys_perf.lua",
    "verif/regress/remote/g6lc_tuning_policy.py",
    "verif/regress/remote/g6lc_tuning_driver.lua",
    "verif/regress/remote/g6lc_hyp8_tuning.py",
    "verif/regress/remote/g6lc_sentinel_dataflow.py",
    "verif/regress/remote/g6lc_pack_age_compare.py",
    "verif/regress/remote/g6lc_pack_assert_cone.py",
    "verif/regress/remote/g6lc_pack_assert_guard.py",
    "verif/regress/remote/g6lc_pack_bit_columns.py",
    "verif/regress/remote/g6lc_pack_columns.py",
    "verif/regress/remote/g6lc_pack_generated_rows.py",
    "verif/regress/remote/g6lc_pack_predicates.py",
    "verif/regress/remote/g6lc_pack_scatter_mask.py",
    "verif/regress/remote/g6lc_pack_wide_mux.py",
    "verif/regress/remote/g6lc_pack_wrapped_columns.py",
    "verif/regress/remote/g6lc_column_tile.h",
    "verif/regress/remote/g6lc_age_compare.h",
    "verif/tb/apu/apu_vlt_policy.py",
    "verif/tb/apu/apu_sim_pgo.py",
    "verif/tb/apu/apu_verilator_pgo.py",
    "verif/tb/apu/apu_source_manifest.py",
    "verif/tb/apu/local-verilator.sh",
    "verif/tb/apu/run-apu-vgtop.sh",
]
rem.run(f"mkdir -p {shlex.quote(SRC + '/verif/regress/remote')} {shlex.quote(SRC + '/verif/tb/apu')}")
for rel in push_files:
    p = ROOT / rel
    if p.is_file():
        dst = f"{SRC}/{rel}"
        rem.run(f"rm -f {shlex.quote(dst)}")
        rem.push(p, dst)

script = r"""#!/usr/bin/env bash
set -euo pipefail
source /opt/testharness/env.sh
export PATH="/opt/testharness/toolchains/lua-5.4.7/bin:$PATH"
SRC=/opt/testharness/runs/apu-opt-ab/source
OUT=/opt/testharness/runs/apu-opt-ab/builds/base
VLT=/opt/testharness/toolchains/verilator-v5.008-g6lc-clkskip
export VERILATOR="$VLT/bin/verilator"
export VERILATOR_ROOT="$VLT/runtime"
export CVA6_REPO_DIR="$SRC"
export CCACHE_DIR=/opt/testharness/cache/ccache
export VERILATOR_UNROLL_COUNT=256
export VERILATOR_UNROLL_STMTS=131072
export VERILATOR_UNROLL_ROLL_NARROW=0

mkdir -p "$OUT/sim"
echo "=== 1. Check Verilator version & flags ==="
"$VLT/bin/verilator_bin" --version
mapfile -t VFLAGS < <(python3 "$SRC/verif/tb/apu/apu_vlt_policy.py" --flags)
printf '  %s\n' "${VFLAGS[@]}"

echo "=== 2. Quick lint for exact UNOPTFLAT sites ==="
"$VLT/bin/verilator_bin" --lint-only -Wall -Wwarn-UNOPTFLAT \
  -Wno-TIMESCALEMOD -Wno-UNUSED -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
  -Wno-BLKSEQ -Wno-SYNCASYNCNET -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY \
  -Wno-BLKANDNBLK -Wno-SELRANGE -Wno-LITENDIAN -Wno-EOFNEWLINE -Wno-UNSIGNED \
  -Wno-COMBDLY -Wno-LATCH -Wno-BLKLOOPINIT -Wno-WIDTH -Wno-CASEINCOMPLETE \
  -Wno-UNDRIVEN -Wno-PINMISSING -Wno-IMPLICIT -Wno-VARHIDDEN -Wno-UNUSEDSIGNAL \
  -Wno-UNUSEDPARAM -Wno-MULTIDRIVEN -Wno-ALWCOMBORDER -Wno-fatal \
  -f "$SRC/corev_apu/apu/Flist.apu_vgtop" \
  "$SRC/verif/tb/apu/tb_apu_mp_mem.sv" \
  "$SRC/verif/tb/apu/tb_g6lc_apu_vgtop.sv" \
  --top-module tb_g6lc_apu_vgtop 2>&1 | grep -i "UNOPTFLAT" | head -80 || true

echo "=== 3. Verilate + build BASELINE (with --dumpi-sentinel 1) ==="
t0=$(date +%s)
"$VLT/bin/verilator_bin" --cc --exe --main --timing --assert -Wall \
  "${VFLAGS[@]}" --dumpi-sentinel 1 \
  -Wno-TIMESCALEMOD -Wno-UNUSED -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
  -Wno-BLKSEQ -Wno-SYNCASYNCNET -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY \
  "$SRC/verif/tb/apu/apu_axi.vlt" "$SRC/verif/tb/apu/apu_exec.vlt" \
  -f "$SRC/corev_apu/apu/Flist.apu_vgtop" \
  "$SRC/verif/tb/apu/tb_apu_mp_mem.sv" \
  "$SRC/verif/tb/apu/tb_g6lc_apu_vgtop.sv" \
  --top-module tb_g6lc_apu_vgtop \
  -Mdir "$OUT/sim" -o tb_g6lc_apu_vgtop \
  > "$OUT/verilate.log" 2>&1
t1=$(date +%s)
echo "VERILATE OK in $((t1-t0))s"

make -C "$OUT/sim" -f Vtb_g6lc_apu_vgtop.mk -j12 \
  CXX="ccache g++" LINK="g++" \
  OPT_FAST="-O3" OPT_SLOW="-O2" OPT_GLOBAL="-O2" \
  > "$OUT/build.log" 2>&1
t2=$(date +%s)
echo "BUILD OK in $((t2-t1))s (total $((t2-t0))s)"
size "$OUT/sim/tb_g6lc_apu_vgtop"

echo "=== 4. Sentinel DFG analysis ==="
python3 - "$SRC" "$OUT/sim" <<'PY'
import sys, json, glob
from collections import Counter
sys.path.insert(0, sys.argv[1] + "/verif/regress/remote")
from g6lc_sentinel_dataflow import dataflow_index

sim = sys.argv[2]
files = sorted(glob.glob(f"{sim}/*_sentinel_dfg*.json"))
print(f"Sentinel DFG files: {len(files)}")
op_counts = Counter()
probe_counts = Counter()
mod_hits = Counter()
details = []
for f in files:
    raw = json.loads(open(f).read())
    idx = dataflow_index(raw)
    for r in idx.get("regions", ()):
        op_counts[r.get("operation")] += 1
        for pr in r.get("probe_candidates", ()):
            probe_counts[pr] += 1
        if r.get("pack_byte_plane"):
            probe_counts["pack_byte_plane"] += 1
        mod_hits[(idx.get("module",""), r.get("operation",""))] += 1
        if len(details) < 15 and r.get("operation") != "masked_reduction":
            details.append((idx.get("module",""), r))
print("  region ops:", dict(op_counts))
print("  probe candidates:", dict(probe_counts))
print("  top (module, op):", mod_hits.most_common(12))
for mod, r in details[:10]:
    print(f"  sample: mod={mod} op={r.get('operation')} bits={r.get('output_bits') or r.get('side')} stride={r.get('stride')} probes={r.get('probe_candidates')} file={r.get('file')}:{r.get('line')}")
PY

echo "=== 5. Baseline quick cohort benchmark + perf stat + perf record ==="
cd "$SRC/verif/tb/apu"
COHORT="ue_cpos_imm_copy_1 ue_gpos_fsubocopy_1 ue_cpos_math450_1 ue_gpos_mrt8_1 ue_cpos_xfer_big_1 ue_gpos_tri_1"
python3 - "$OUT/sim/tb_g6lc_apu_vgtop" $COHORT <<'PY'
import sys, subprocess, re, time
sim = sys.argv[1]
sessions = sys.argv[2:]
tot_cyc = 0; tot_wall = 0.0; tot_cpu = 0.0
for v in sessions:
    xok = ["+xf_ok"] if v.startswith("ue_cpos_") else []
    t0 = time.perf_counter()
    p = subprocess.run(["/usr/bin/time", "-f", "CPU=%U %S", sim, f"+vec={v}"] + xok,
                       capture_output=True, text=True)
    dt = time.perf_counter() - t0
    out = p.stdout + "\n" + p.stderr
    c = int(re.findall(r"cycles=(\d+)", out)[-1])
    ok = "PASS tb_g6lc_apu_vgtop" in out
    u, s = map(float, re.findall(r"CPU=([\d.]+) ([\d.]+)", out)[-1])
    cpu = u + s
    tot_cyc += c; tot_wall += dt; tot_cpu += cpu
    print(f"  {v:24s} pass={int(ok)} cyc={c:>9,d} wall={dt:6.2f}s cpu={cpu:6.2f}s -> {c/cpu:8,.0f} cyc/s")
print(f"BASE COHORT TOTAL: {tot_cyc:,d} cyc wall={tot_wall:.2f}s cpu={tot_cpu:.2f}s -> {tot_cyc/tot_cpu:,.0f} cyc/s (wall {tot_cyc/tot_wall:,.0f})")
PY

echo "=== 6. perf stat on ue_cpos_xfer_big_1 (720k cyc) + ue_gpos_mrt8_1 (543k cyc) ==="
perf stat -e cycles:u,instructions:u,L1-icache-load-misses:u,L1-dcache-load-misses:u,branch-instructions:u,branch-misses:u -- \
  "$OUT/sim/tb_g6lc_apu_vgtop" +vec=ue_cpos_xfer_big_1 +xf_ok 2>&1 | tail -20
perf stat -e cycles:u,instructions:u,L1-icache-load-misses:u,L1-dcache-load-misses:u,branch-instructions:u,branch-misses:u -- \
  "$OUT/sim/tb_g6lc_apu_vgtop" +vec=ue_gpos_mrt8_1 2>&1 | tail -20

echo "=== 7. perf record top hotspots (ue_cpos_xfer_big_1 & ue_gpos_mrt8_1) ==="
perf record -q -o "$OUT/perf_xfer.data" -e cycles:u -- "$OUT/sim/tb_g6lc_apu_vgtop" +vec=ue_cpos_xfer_big_1 +xf_ok >/dev/null 2>&1
echo "--- top symbols: ue_cpos_xfer_big_1 ---"
perf report -i "$OUT/perf_xfer.data" --stdio --no-children --percent-limit 0.8 2>/dev/null | head -45
perf record -q -o "$OUT/perf_mrt8.data" -e cycles:u -- "$OUT/sim/tb_g6lc_apu_vgtop" +vec=ue_gpos_mrt8_1 >/dev/null 2>&1
echo "--- top symbols: ue_gpos_mrt8_1 ---"
perf report -i "$OUT/perf_mrt8.data" --stdio --no-children --percent-limit 0.8 2>/dev/null | head -45
"""
Path("/tmp/remote_base_profile.sh").write_text(script)
rem.push(Path("/tmp/remote_base_profile.sh"), f"{RUNDIR}/remote_base_profile.sh")
rc = rem.run(f"chmod +x {RUNDIR}/remote_base_profile.sh && bash {RUNDIR}/remote_base_profile.sh")
sys.exit(rc)
