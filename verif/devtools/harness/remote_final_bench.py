#!/usr/bin/env python3
"""Run step 3 (shwave verilate check) + step 4 (15-session interleaved A/B) on ovh_calltorch."""
import subprocess, re, time, os, sys
from pathlib import Path

RUNDIR = Path("/opt/testharness/runs/apu-opt-ab")
SRC = RUNDIR / "source"
OUT = RUNDIR / "builds/prod_final"
VLT = Path("/opt/testharness/toolchains/verilator-v5.008-g6lc-clkskip")

print("=== 3. Verify 0 UNOPTFLAT & 0 hybrid on tb_g6lc_apu_shwave with updated apu_exec.vlt ===", flush=True)
env = dict(os.environ, CVA6_REPO_DIR=str(SRC), VERILATOR_ROOT=str(VLT / "runtime"))
p = subprocess.run([
    str(VLT / "bin/verilator_bin"), "--cc", "--timing", "--assert", "-Wall",
    "--unroll-count", "256", "--unroll-stmts", "131072", "--stats",
    "-Wno-TIMESCALEMOD", "-Wno-UNUSED", "-Wno-WIDTHEXPAND", "-Wno-WIDTHTRUNC",
    "-Wno-BLKSEQ", "-Wno-SYNCASYNCNET", "-Wno-DECLFILENAME", "-Wno-PINCONNECTEMPTY",
    str(SRC / "verif/tb/apu/apu_axi.vlt"), str(SRC / "verif/tb/apu/apu_exec.vlt"),
    "-f", str(SRC / "corev_apu/apu/Flist.apu_shcore"),
    str(SRC / "vendor/pulp-platform/tech_cells_generic/src/rtl/tc_sram.sv"),
    str(SRC / "verif/tb/apu/tb_g6lc_apu_shwave.sv"),
    "--top-module", "tb_g6lc_apu_shwave",
    "-Mdir", str(OUT / "shwave_check"),
], env=env, capture_output=True, text=True)
if p.returncode != 0:
    print("SHWAVE VERILATE FAILED:", (p.stdout + p.stderr)[-800:])
    sys.exit(1)
st = (OUT / "shwave_check/Vtb_g6lc_apu_shwave__stats.txt").read_text(errors="replace")
print("SHWAVE VERILATE CLEAN (0 errors)")
for ln in st.splitlines():
    if any(k in ln for k in ("UNOPTFLAT", "hybrid", "size of region: Active", "Split packed")):
        print("  " + ln.strip())

print("\n=== 4. Interleaved A/B across 15 diverse ue_* sessions (dev cohorts + heavy compute/graphics) ===", flush=True)
bins = {
    "base_nopgo": str(RUNDIR / "builds/base/sim/tb_g6lc_apu_vgtop"),
    "base_pgo":   str(RUNDIR / "builds/r2b_base_pgo/sim/tb_g6lc_apu_vgtop"),
    "prod_opt":   str(OUT / "sim/tb_g6lc_apu_vgtop"),
}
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
print(f"{'session':26s} {'cycles':>9s} {'base_nopgo':>11s} {'base_pgo':>11s} {'prod_opt':>11s} {'vs_nopgo':>9s} {'vs_pgo':>8s}", flush=True)
for idx, v in enumerate(sessions):
    xok = ["+xf_ok"] if v.startswith("ue_cpos_") else []
    order = list(bins.keys())
    if idx % 2 == 1:
        order.reverse()
    res = {}
    for arm in order:
        t0 = time.perf_counter()
        pr = subprocess.run(["/usr/bin/time", "-f", "CPU=%U %S", bins[arm], f"+vec={v}", *xok],
                            cwd=str(SRC / "verif/tb/apu"), capture_output=True, text=True)
        dt = time.perf_counter() - t0
        out = pr.stdout + "\n" + pr.stderr
        ok = "PASS tb_g6lc_apu_vgtop" in out
        cs = re.findall(r"cycles=(\d+)", out)
        ts = re.findall(r"CPU=([\d.]+) ([\d.]+)", out)
        if not ok or not cs or not ts:
            print(f"FAIL {arm} on {v}!\n{out[-400:]}"); sys.exit(1)
        c = int(cs[-1])
        cpu = float(ts[-1][0]) + float(ts[-1][1])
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
for arm in ("base_nopgo", "base_pgo", "prod_opt"):
    c, w, u, n = tot[arm]
    r = c / w
    print(f"TOTAL {arm:12s}: {n}/15 pass | {c:10,d} cyc | wall={w:6.2f}s ({r:9,.0f} cyc/s) | cpu={u:6.2f}s ({c/u:9,.0f} cyc/s) | {r/r_nopgo:.2f}x vs nopgo | {r/r_pgo:.2f}x vs pgo")
