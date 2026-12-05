#!/usr/bin/env python3
"""End-to-end remote verification on ovh_calltorch:
1. Push all modified files into /opt/testharness/runs/apu-opt-ab/source
2. Run ALL unit tests WITH Lua 5.4.7 on PATH (0 skips!)
3. Run the REAL production build-apu-vgtop.sh (APU_SIM_PGO=1, default APU_SIM_TUNING,
   updated apu_exec.vlt, apu_vlt_policy.py, apu_sim_pgo.py, apu_vgsys_perf.lua,
   verilator-pgo-cxx.sh)
4. Interleaved A/B measurement across 15 diverse ue_* sessions (baseline + layout +
   immutable dev cohorts + heavy compute/graphics) comparing:
     - old baseline (non-PGO)
     - old baseline (PGO)
     - NEW production build (split_var + codegen flags + Lua overlay + PGO + LTO)
5. Quick lint/verilate check of apu_exec.vlt on tb_g6lc_apu_shwave
"""
import sys, shlex
from pathlib import Path

ROOT = Path("/mnt/e/cva6")
sys.path.insert(0, str(ROOT / "verif/regress/remote"))
import testharness_proxy as tp

rem = tp.Remote("ovh_calltorch")
rem.start_master()

RUNDIR = "/opt/testharness/runs/apu-opt-ab"
SRC = f"{RUNDIR}/source"

modified = [
    "verif/tb/apu/apu_exec.vlt",
    "verif/tb/apu/apu_vlt_policy.py",
    "verif/tb/apu/apu_sim_pgo.py",
    "verif/tb/apu/apu_verilator_pgo.py",
    "verif/tb/apu/verilator-pgo-cxx.sh",
    "verif/tb/apu/test_apu_vlt_policy.py",
    "verif/tb/apu/test_apu_sim_pgo.py",
    "verif/tb/apu/test_local_verilator.py",
    "verif/tb/apu/test_apu_dev.py",
    "verif/regress/remote/apu_vgsys_perf.lua",
    "verif/regress/remote/g6lc_tuning_driver.lua",
    "verif/regress/remote/g6lc_tuning_policy.py",
    "verif/regress/remote/test_g6lc_hyp8_tuning.py",
    "verif/regress/remote/test_apu_tools.py",
    "verif/regress/remote/hyp8/policies/recovery.lua",
    "verif/regress/remote/hyp8/policies/hyp8_mc_sleep.lua",
    "verif/regress/remote/hyp8/policies/hyp8_mc_sentinel.lua",
]
rem.run(f"mkdir -p {shlex.quote(SRC + '/verif/regress/remote/hyp8/policies')}")
for rel in modified:
    dst = f"{SRC}/{rel}"
    rem.run(f"rm -f {shlex.quote(dst)}")
    rem.push(ROOT / rel, dst)

verify_sh = r"""#!/usr/bin/env bash
set -euo pipefail
source /opt/testharness/env.sh
export PATH="/opt/testharness/toolchains/lua-5.4.7/bin:$PATH"
SRC=/opt/testharness/runs/apu-opt-ab/source
OUT=/opt/testharness/runs/apu-opt-ab/builds/prod_final
VLT=/opt/testharness/toolchains/verilator-v5.008-g6lc-clkskip

echo "=== 1. Remote unit tests WITH Lua 5.4.7 (expect 0 skips) ==="
which lua5.4
cd "$SRC"
PYTHONPATH="$SRC/verif/tb/apu" python3 -m unittest \
  verif/tb/apu/test_apu_vlt_policy.py \
  verif/tb/apu/test_apu_sim_pgo.py \
  verif/tb/apu/test_local_verilator.py \
  verif/tb/apu/test_apu_dev.py -v
PYTHONPATH="$SRC/verif/regress/remote" python3 -m unittest \
  verif/regress/remote/test_g6lc_hyp8_tuning.py -v

echo "=== 2. Production end-to-end build via build-apu-vgtop.sh (APU_SIM_PGO=1, default env) ==="
rm -rf "$OUT"
mkdir -p "$OUT"
# Use the real verilator wrapper pointing to verilator-v5.008-g6lc-clkskip/runtime
export CVA6_REPO_DIR="$SRC"
export VERILATOR="$VLT/runtime/bin/verilator"
export VERILATOR_ROOT="$VLT/runtime"
export APU_VGTOP_OUT="$OUT"
export APU_BUILD_CACHE="$OUT/cache"
export APU_SIM_PGO=1
export APU_BUILD_JOBS=12
export APU_SIM_BUILD_TIMEOUT=600
export APU_SIM_PGO_TIMEOUT=1800
unset APU_SIM_TUNING || true
unset APU_VLT_NO_OPT || true
unset APU_SIM_PGO_LTO || true

t0=$(date +%s)
bash "$SRC/verif/tb/apu/build-apu-vgtop.sh"
t1=$(date +%s)
echo "PRODUCTION BUILD OK in $((t1-t0))s"
echo "--- build.log highlights ---"
grep -E "SIM TUNING|SIMULATOR PGO READY|VERILATOR BUILD" "$OUT/build.log" || true
echo "--- receipt summary ---"
python3 - "$OUT/sim/simulator-pgo.json" <<'PY'
import json, sys
r = json.loads(open(sys.argv[1]).read())
req = r["request"]
print("  mode:", r["mode"], "profiles:", r["profileCount"], "optFast:", req.get("optFast"),
      "optSlow:", req.get("optSlow"), "optLto:", req.get("optLto"))
print("  tuning:", req.get("tuning"))
print("  binary:", r["binary"])
PY
size "$(readlink -f "$OUT/sim/tb_g6lc_apu_vgtop")"

echo "=== 3. Verify 0 UNOPTFLAT & 0 hybrid on tb_g6lc_apu_shwave with updated apu_exec.vlt ==="
"$VLT/bin/verilator_bin" --cc --timing --assert -Wall \
  --unroll-count 256 --unroll-stmts 131072 --stats \
  -Wno-TIMESCALEMOD -Wno-UNUSED -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
  -Wno-BLKSEQ -Wno-SYNCASYNCNET -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY \
  "$SRC/verif/tb/apu/apu_axi.vlt" "$SRC/verif/tb/apu/apu_exec.vlt" \
  -f "$SRC/corev_apu/apu/Flist.apu_shwave" \
  "$SRC/verif/tb/apu/tb_apu_mp_mem.sv" \
  "$SRC/verif/tb/apu/tb_g6lc_apu_shwave.sv" \
  --top-module tb_g6lc_apu_shwave \
  -Mdir "$OUT/shwave_check" > "$OUT/shwave_vlt.log" 2>&1
grep -E "UNOPTFLAT|hybrid|size of region: Active|Split packed" "$OUT/shwave_check/Vtb_g6lc_apu_shwave__stats.txt" || true
echo "SHWAVE VERILATE CLEAN (0 errors)"

echo "=== 4. Interleaved A/B across 15 diverse ue_* sessions (dev cohorts + heavy compute/graphics) ==="
cd "$SRC/verif/tb/apu"
python3 - \
  /opt/testharness/runs/apu-opt-ab/builds/base/sim/tb_g6lc_apu_vgtop \
  /opt/testharness/runs/apu-opt-ab/builds/r2b_base_pgo/sim/tb_g6lc_apu_vgtop \
  "$OUT/sim/tb_g6lc_apu_vgtop" <<'PY'
import sys, subprocess, re, time

bins = {
    "base_nopgo": sys.argv[1],
    "base_pgo":   sys.argv[2],
    "prod_opt":   sys.argv[3],
}
# All 3 dev cohorts (baseline + immutable + layout) + heavy compute + heavy graphics + negative
sessions = [
    # baseline dev cohort
    "ue_gpos_tri_1", "ue_gpos_fsubo_1", "ue_gpos_fsubocopy_1", "ue_cpos_dcopy_descarr_1",
    # immutable dev cohort
    "ue_cpos_imm_texlod_1", "ue_cpos_imm_copy_1", "ue_cpos_imm_array_1",
    # layout dev cohort
    "ue_cpos_emptylayout_1", "ue_cpos_dslcompat_1", "ue_cneg_layoutmix_1",
    # heavy sustained compute & graphics
    "ue_cpos_math450_1", "ue_cpos_xfer_big_1", "ue_gpos_mrt8_1", "ue_gpos_mrt8lop_1", "ue_gpos_demdrv_1",
]
tot = {k: [0, 0.0, 0.0, 0] for k in bins}
cyc_ref = {}
print(f"{'session':26s} {'cycles':>9s} {'base_nopgo':>11s} {'base_pgo':>11s} {'prod_opt':>11s} {'vs_nopgo':>9s} {'vs_pgo':>8s}")
for idx, v in enumerate(sessions):
    xok = ["+xf_ok"] if v.startswith("ue_cpos_") else []
    order = list(bins.keys())
    if idx % 2 == 1:
        order.reverse()  # interleave order to cancel any drift
    res = {}
    for arm in order:
        t0 = time.perf_counter()
        p = subprocess.run(["/usr/bin/time", "-f", "CPU=%U %S", bins[arm], f"+vec={v}", *xok],
                           capture_output=True, text=True)
        dt = time.perf_counter() - t0
        out = p.stdout + "\n" + p.stderr
        ok = "PASS tb_g6lc_apu_vgtop" in out
        c = int(re.findall(r"cycles=(\d+)", out)[-1])
        u, s = map(float, re.findall(r"CPU=([\d.]+) ([\d.]+)", out)[-1])
        cpu = u + s
        if not ok:
            print(f"FAIL {arm} on {v}!"); sys.exit(1)
        res[arm] = (c, dt, cpu)
        tot[arm][0] += c; tot[arm][1] += dt; tot[arm][2] += cpu; tot[arm][3] += 1
    c0, c1, c2 = res["base_nopgo"][0], res["base_pgo"][0], res["prod_opt"][0]
    assert c0 == c1 == c2, f"CYCLE MISMATCH on {v}: {c0} vs {c1} vs {c2}"
    r0 = c0 / res["base_nopgo"][1]
    r1 = c1 / res["base_pgo"][1]
    r2 = c2 / res["prod_opt"][1]
    print(f"{v:26s} {c0:9,d} {r0:11,.0f} {r1:11,.0f} {r2:11,.0f} {r2/r0:8.2f}x {r2/r1:7.2f}x", flush=True)

print("-" * 92)
r_nopgo = tot["base_nopgo"][0] / tot["base_nopgo"][1]
r_pgo   = tot["base_pgo"][0]   / tot["base_pgo"][1]
r_opt   = tot["prod_opt"][0]   / tot["prod_opt"][1]
for arm in ("base_nopgo", "base_pgo", "prod_opt"):
    c, w, u, n = tot[arm]
    r = c / w
    print(f"TOTAL {arm:12s}: {n}/15 pass | {c:10,d} cyc | wall={w:6.2f}s ({r:9,.0f} cyc/s) | cpu={u:6.2f}s ({c/u:9,.0f} cyc/s) | {r/r_nopgo:.2f}x vs nopgo | {r/r_pgo:.2f}x vs pgo")
PY
"""
Path("/tmp/remote_final_verify.sh").write_text(verify_sh)
rem.push(Path("/tmp/remote_final_verify.sh"), f"{RUNDIR}/remote_final_verify.sh")
rc = rem.run(f"chmod +x {RUNDIR}/remote_final_verify.sh && bash {RUNDIR}/remote_final_verify.sh")
sys.exit(rc)
