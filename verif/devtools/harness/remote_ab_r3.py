#!/usr/bin/env python3
"""Quick Round 3 ablation on ovh_calltorch:
1. perf record on r2b_opt_pgo_lto (154.7k cyc/s) to see remaining hotspots
2. Ablate inline-mult (2000 vs 500) and output-split-cfuncs (default vs 2000) under PGO+LTO
3. Test OPT_SLOW=-O1 vs -O2 and -fipa-pta / -fno-plt under PGO+LTO
4. Test Lua policy pre-verilate + overlay end-to-end
"""
import subprocess, re, time, os, sys, shutil
from collections import defaultdict
from pathlib import Path

RUNDIR = Path("/opt/testharness/runs/apu-opt-ab")
SRC = RUNDIR / "source"
VLT = Path("/opt/testharness/toolchains/verilator-v5.008-g6lc-clkskip")
SPLIT_VLT = RUNDIR / "apu_exec_split.vlt"
COHORT = [
    "ue_cpos_imm_copy_1",
    "ue_gpos_fsubocopy_1",
    "ue_cpos_math450_1",
    "ue_gpos_mrt8_1",
    "ue_cpos_xfer_big_1",
    "ue_gpos_tri_1",
]
TRAIN = [("ue_cpos_imm_copy_1", ["+xf_ok"]), ("ue_gpos_fsubocopy_1", [])]
ENV = dict(os.environ)
ENV["PATH"] = f"/opt/testharness/toolchains/gcc-16.2.0-znver4/bin:/opt/testharness/toolchains/lua-5.4.7/bin:{ENV['PATH']}"
ENV["VERILATOR_ROOT"] = str(VLT / "runtime")
ENV["CVA6_REPO_DIR"] = str(SRC)
ENV["CCACHE_DISABLE"] = "1"
ENV["VERILATOR_UNROLL_COUNT"] = "256"
ENV["VERILATOR_UNROLL_STMTS"] = "131072"
ENV["VERILATOR_UNROLL_ROLL_NARROW"] = "0"

print("=== 1. perf record on r2b_opt_pgo_lto (154.7k cyc/s) ===", flush=True)
lto_bin = RUNDIR / "builds/r2b_opt_pgo_lto/sim/tb_g6lc_apu_vgtop"
pd = RUNDIR / "builds/r2b_opt_pgo_lto/perf_xfer.data"
subprocess.run(["perf", "record", "-q", "-o", str(pd), "-e", "cycles:u", "--",
                str(lto_bin), "+vec=ue_cpos_xfer_big_1", "+xf_ok"],
               cwd=str(SRC / "verif/tb/apu"), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
pr = subprocess.run(["perf", "report", "-i", str(pd), "--stdio", "--no-children", "--percent-limit", "0.3"],
                    capture_output=True, text=True).stdout
for ln in pr.splitlines():
    if re.match(r"\s*[\d.]+%", ln):
        print("  " + ln[:135])

def bench_arm(name, binary):
    tot_c = 0; tot_wall = 0.0; tot_cpu = 0.0; fails = 0
    for v in COHORT:
        xok = ["+xf_ok"] if v.startswith("ue_cpos_") else []
        t0 = time.perf_counter()
        p = subprocess.run(["/usr/bin/time", "-f", "CPU=%U %S", str(binary),
                            f"+vec={v}", *xok],
                           cwd=str(SRC / "verif/tb/apu"),
                           capture_output=True, text=True)
        dt = time.perf_counter() - t0
        out = p.stdout + "\n" + p.stderr
        ok = "PASS tb_g6lc_apu_vgtop" in out
        cs = re.findall(r"cycles=(\d+)", out)
        ts = re.findall(r"CPU=([\d.]+) ([\d.]+)", out)
        if not ok or not cs or not ts:
            fails += 1; continue
        tot_c += int(cs[-1]); tot_wall += dt; tot_cpu += float(ts[-1][0]) + float(ts[-1][1])
    ps = subprocess.run([
        "perf", "stat", "-e", "cycles:u,instructions:u,L1-icache-load-misses:u,L1-dcache-load-misses:u,branch-misses:u",
        "--", str(binary), "+vec=ue_cpos_xfer_big_1", "+xf_ok"
    ], cwd=str(SRC / "verif/tb/apu"), capture_output=True, text=True).stderr
    def gp(ev):
        m = re.search(rf"([\d,]+)\s+{ev}", ps)
        return int(m.group(1).replace(",", "")) if m else 0
    cyc_u = gp("cycles:u"); ins_u = gp("instructions:u")
    i1 = gp("L1-icache-load-misses"); d1 = gp("L1-dcache-load-misses"); bm = gp("branch-misses")
    ipc = ins_u / cyc_u if cyc_u else 0.0
    print(f"  BENCH {name:24s}: pass={len(COHORT)-fails}/{len(COHORT)} cyc={tot_c:,d} "
          f"wall={tot_wall:5.2f}s ({tot_c/tot_wall:7,.0f} cyc/s) | "
          f"Ir/c={ins_u/720785:,.0f} IPC={ipc:.2f} I1/c={i1/720785:.0f} D1/c={d1/720785:.0f} bm/c={bm/720785:.0f}", flush=True)
    return tot_c / tot_wall

def build_pgo_lto(name, vlt_extra, cxx_flags="-march=native -DVL_SIMD_PREFER_512 -fno-semantic-interposition"):
    out = RUNDIR / "builds" / name
    sim = out / "sim"; prof = out / "profile"
    if out.exists(): shutil.rmtree(out)
    sim.mkdir(parents=True); prof.mkdir(parents=True)
    cmd = [
        str(VLT / "bin/verilator_bin"), "--cc", "--exe", "--main", "--timing", "--assert", "-Wall",
        "--unroll-count", "256", "--unroll-stmts", "131072", "--stats",
        "--x-initial", "fast",
        "-CFLAGS", cxx_flags,
        "-MAKEFLAGS", "OPT_FAST=-O3 OPT_SLOW=-O1 OPT_GLOBAL=-O2",
        *vlt_extra,
        "-Wno-TIMESCALEMOD", "-Wno-UNUSED", "-Wno-WIDTHEXPAND", "-Wno-WIDTHTRUNC",
        "-Wno-BLKSEQ", "-Wno-SYNCASYNCNET", "-Wno-DECLFILENAME", "-Wno-PINCONNECTEMPTY",
        "-Wno-SPLITVAR",
        str(SRC / "verif/tb/apu/apu_axi.vlt"), str(SPLIT_VLT),
        "-f", str(SRC / "corev_apu/apu/Flist.apu_vgtop"),
        str(SRC / "verif/tb/apu/tb_apu_mp_mem.sv"),
        str(SRC / "verif/tb/apu/tb_g6lc_apu_vgtop.sv"),
        "--top-module", "tb_g6lc_apu_vgtop",
        "-Mdir", str(sim), "-o", "tb_g6lc_apu_vgtop",
    ]
    t0 = time.time()
    p = subprocess.run(cmd, env=ENV, capture_output=True, text=True)
    if p.returncode != 0:
        print(f"[{name}] VLT FAIL"); return None
    tv = time.time() - t0
    tp = subprocess.run([
        "python3", str(SRC / "verif/regress/remote/g6lc_hyp8_tuning.py"),
        str(sim), "--plugin", str(SRC / "verif/regress/remote/apu_vgsys_perf.lua"),
        "--prefix", "Vtb_g6lc_apu_vgtop",
    ], env=ENV, capture_output=True, text=True)
    rules_arg = ["-f", str(sim / "hyp8-packed-tiled/rules.mk")] if tp.returncode == 0 else []
    gen_cxx = f"g++ -fprofile-generate={prof}"
    p1 = subprocess.run([
        "make", "-C", str(sim), "-f", "Vtb_g6lc_apu_vgtop.mk", *rules_arg, "-j12", "-B",
        "OBJCACHE=", f"CXX={gen_cxx}", f"LINK={gen_cxx}",
        "OPT_FAST=-O3", "OPT_SLOW=-O1", "OPT_GLOBAL=-O2",
    ], env=ENV, capture_output=True, text=True)
    if p1.returncode != 0:
        print(f"[{name}] GEN FAIL: {(p1.stdout+p1.stderr)[-400:]}"); return None
    for v, xok in TRAIN:
        pt = subprocess.run([str(sim / "tb_g6lc_apu_vgtop"), f"+vec={v}", *xok],
                            cwd=str(SRC / "verif/tb/apu"), capture_output=True, text=True)
        if "PASS tb_g6lc_apu_vgtop" not in pt.stdout:
            print(f"[{name}] TRAIN FAIL"); return None
    use_cxx = f"g++ -fprofile-use={prof} -fprofile-correction -Wno-error=missing-profile -flto=auto"
    p2 = subprocess.run([
        "make", "-C", str(sim), "-f", "Vtb_g6lc_apu_vgtop.mk", *rules_arg, "-j12", "-B",
        "OBJCACHE=", f"CXX={use_cxx}", f"LINK={use_cxx}",
        "OPT_FAST=-O3", "OPT_SLOW=-O1", "OPT_GLOBAL=-O2",
    ], env=ENV, capture_output=True, text=True)
    if p2.returncode != 0:
        print(f"[{name}] USE FAIL: {(p2.stdout+p2.stderr)[-400:]}"); return None
    tot = time.time() - t0
    sz = subprocess.check_output(["size", str(sim / "tb_g6lc_apu_vgtop")], text=True).splitlines()[1].split()[0]
    print(f"[{name:22s}] total_build={tot:5.1f}s text={int(sz)/1e6:.2f}MB", flush=True)
    return sim / "tb_g6lc_apu_vgtop"

print("\n=== 2. Round 3 Ablation (all PGO + LTO + split_var + x-initial fast + Lua) ===", flush=True)
w_ref = bench_arm("r2b_opt_pgo_lto(ref)", lto_bin)
res = [("r2b_inlm500_sc2k", w_ref)]

# Variant A: default inline-mult (2000), no output-split-cfuncs override
b = build_pgo_lto("r3_def_inlm_sc", [])
if b: res.append(("r3_def_inlm_sc", bench_arm("r3_def_inlm_sc", b)))

# Variant B: inline-mult 500, NO output-split-cfuncs override
b = build_pgo_lto("r3_inlm500_defsc", ["--inline-mult", "500"])
if b: res.append(("r3_inlm500_defsc", bench_arm("r3_inlm500_defsc", b)))

# Variant C: inline-mult 500 + output-split-cfuncs 2000 + -fno-plt + --x-assign 0 --x-initial 0
b = build_pgo_lto("r3_x0_noplt", ["--inline-mult", "500", "--output-split-cfuncs", "2000", "--x-assign", "0", "--x-initial", "0"],
                  cxx_flags="-march=native -DVL_SIMD_PREFER_512 -fno-semantic-interposition -fno-plt")
if b: res.append(("r3_x0_noplt", bench_arm("r3_x0_noplt", b)))

print("\n=== Round 3 Summary (vs r2b_inlm500_sc2k) ===")
for name, wps in res:
    print(f"  {name:24s}: {wps:9,.0f} cyc/s  ({wps/w_ref:5.3f}x, {(wps/w_ref-1)*100:+6.1f}%)")
