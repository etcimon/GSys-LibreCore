#!/usr/bin/env python3
"""Remote Round 2B A/B matrix on ovh_calltorch (Zen 4, GCC 16.2.0, -j12):
Measures Simulator PGO + Lua assert-guard-hoist + split_var + x-initial fast
+ inline-mult 500 + output-split-cfuncs 2000 + -fno-semantic-interposition
+ -flto=auto + --threads 2/4.
"""
import subprocess, re, time, os, sys, shutil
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
TRAIN = [
    ("ue_cpos_imm_copy_1", ["+xf_ok"]),
    ("ue_gpos_fsubocopy_1", []),
]
ENV = dict(os.environ)
ENV["PATH"] = f"/opt/testharness/toolchains/gcc-16.2.0-znver4/bin:/opt/testharness/toolchains/lua-5.4.7/bin:{ENV['PATH']}"
ENV["VERILATOR_ROOT"] = str(VLT / "runtime")
ENV["CVA6_REPO_DIR"] = str(SRC)
ENV["CCACHE_DISABLE"] = "1"
ENV["VERILATOR_UNROLL_COUNT"] = "256"
ENV["VERILATOR_UNROLL_STMTS"] = "131072"
ENV["VERILATOR_UNROLL_ROLL_NARROW"] = "0"

def bench_arm(name, binary, extra_args=()):
    tot_c = 0; tot_wall = 0.0; tot_cpu = 0.0; fails = 0
    for v in COHORT:
        xok = ["+xf_ok"] if v.startswith("ue_cpos_") else []
        t0 = time.perf_counter()
        p = subprocess.run(["/usr/bin/time", "-f", "CPU=%U %S", str(binary),
                            f"+vec={v}", *xok, *extra_args],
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
        "--", str(binary), "+vec=ue_cpos_xfer_big_1", "+xf_ok", *extra_args
    ], cwd=str(SRC / "verif/tb/apu"), capture_output=True, text=True).stderr
    def gp(ev):
        m = re.search(rf"([\d,]+)\s+{ev}", ps)
        return int(m.group(1).replace(",", "")) if m else 0
    cyc_u = gp("cycles:u"); ins_u = gp("instructions:u")
    i1 = gp("L1-icache-load-misses"); d1 = gp("L1-dcache-load-misses"); bm = gp("branch-misses")
    ipc = ins_u / cyc_u if cyc_u else 0.0
    print(f"  BENCH {name:24s}: pass={len(COHORT)-fails}/{len(COHORT)} cyc={tot_c:,d} "
          f"wall={tot_wall:5.2f}s ({tot_c/tot_wall:7,.0f} cyc/s) cpu={tot_cpu:5.2f}s | "
          f"Ir/c={ins_u/720785:,.0f} IPC={ipc:.2f} I1/c={i1/720785:.0f} D1/c={d1/720785:.0f} bm/c={bm/720785:.0f}", flush=True)
    return tot_c / tot_wall, tot_c

def build_pgo_arm(name, vlt_extra, exec_vlt, cxx_flags="-march=native -DVL_SIMD_PREFER_512",
                  opt_fast="-O3", opt_slow="-O1", opt_global="-O2",
                  use_lua=False, use_lto=False):
    out = RUNDIR / "builds" / name
    sim = out / "sim"
    prof = out / "profile"
    if out.exists(): shutil.rmtree(out)
    sim.mkdir(parents=True); prof.mkdir(parents=True)
    cmd = [
        str(VLT / "bin/verilator_bin"), "--cc", "--exe", "--main", "--timing", "--assert", "-Wall",
        "--unroll-count", "256", "--unroll-stmts", "131072", "--stats",
        "-CFLAGS", cxx_flags,
        "-MAKEFLAGS", f"OPT_FAST={opt_fast} OPT_SLOW={opt_slow} OPT_GLOBAL={opt_global}",
        *vlt_extra,
        "-Wno-TIMESCALEMOD", "-Wno-UNUSED", "-Wno-WIDTHEXPAND", "-Wno-WIDTHTRUNC",
        "-Wno-BLKSEQ", "-Wno-SYNCASYNCNET", "-Wno-DECLFILENAME", "-Wno-PINCONNECTEMPTY",
        "-Wno-SPLITVAR",
        str(SRC / "verif/tb/apu/apu_axi.vlt"), str(exec_vlt),
        "-f", str(SRC / "corev_apu/apu/Flist.apu_vgtop"),
        str(SRC / "verif/tb/apu/tb_apu_mp_mem.sv"),
        str(SRC / "verif/tb/apu/tb_g6lc_apu_vgtop.sv"),
        "--top-module", "tb_g6lc_apu_vgtop",
        "-Mdir", str(sim), "-o", "tb_g6lc_apu_vgtop",
    ]
    t0 = time.time()
    p = subprocess.run(cmd, env=ENV, capture_output=True, text=True)
    if p.returncode != 0:
        print(f"[{name}] VERILATE FAIL: {(p.stdout+p.stderr)[-600:]}", flush=True); return None
    tv = time.time() - t0
    rules_arg = []
    if use_lua:
        tp = subprocess.run([
            "python3", str(SRC / "verif/regress/remote/g6lc_hyp8_tuning.py"),
            str(sim), "--plugin", str(SRC / "verif/regress/remote/apu_vgsys_perf.lua"),
            "--prefix", "Vtb_g6lc_apu_vgtop",
        ], env=ENV, capture_output=True, text=True)
        if tp.returncode == 0 and (sim / "hyp8-packed-tiled/rules.mk").is_file():
            rules_arg = ["-f", str(sim / "hyp8-packed-tiled/rules.mk")]
            print(f"[{name}] LUA OVERLAY OK: {tp.stdout.strip()[:160]}", flush=True)
        else:
            print(f"[{name}] LUA OVERLAY WARN rc={tp.returncode}: {(tp.stderr+tp.stdout).strip()[:200]}", flush=True)

    # Phase 1: PGO generate (no LTO in generate to keep build fast)
    gen_cxx = f"g++ -fprofile-generate={prof}"
    p1 = subprocess.run([
        "make", "-C", str(sim), "-f", "Vtb_g6lc_apu_vgtop.mk", *rules_arg, "-j12", "-B",
        "OBJCACHE=", f"CXX={gen_cxx}", f"LINK={gen_cxx}",
        f"OPT_FAST={opt_fast}", f"OPT_SLOW={opt_slow}", f"OPT_GLOBAL={opt_global}",
    ], env=ENV, capture_output=True, text=True)
    if p1.returncode != 0:
        print(f"[{name}] PGO-GEN BUILD FAIL: {(p1.stdout+p1.stderr)[-800:]}", flush=True); return None
    tg = time.time() - t0 - tv

    # Train
    for v, xok in TRAIN:
        pt = subprocess.run([str(sim / "tb_g6lc_apu_vgtop"), f"+vec={v}", *xok],
                            cwd=str(SRC / "verif/tb/apu"), capture_output=True, text=True)
        if "PASS tb_g6lc_apu_vgtop" not in pt.stdout:
            print(f"[{name}] TRAIN FAIL on {v}", flush=True); return None
    gcda = list(prof.rglob("*.gcda"))
    tt = time.time() - t0 - tv - tg

    # Phase 2: PGO use (+ optional LTO)
    lto_fl = " -flto=auto" if use_lto else ""
    use_cxx = f"g++ -fprofile-use={prof} -fprofile-correction -Wno-error=missing-profile{lto_fl}"
    p2 = subprocess.run([
        "make", "-C", str(sim), "-f", "Vtb_g6lc_apu_vgtop.mk", *rules_arg, "-j12", "-B",
        "OBJCACHE=", f"CXX={use_cxx}", f"LINK={use_cxx}",
        f"OPT_FAST={opt_fast}", f"OPT_SLOW={opt_slow}", f"OPT_GLOBAL={opt_global}",
    ], env=ENV, capture_output=True, text=True)
    if p2.returncode != 0:
        print(f"[{name}] PGO-USE BUILD FAIL: {(p2.stdout+p2.stderr)[-800:]}", flush=True); return None
    tu = time.time() - t0 - tv - tg - tt
    sz = subprocess.check_output(["size", str(sim / "tb_g6lc_apu_vgtop")], text=True).splitlines()[1].split()[0]
    print(f"[{name:20s}] vlt={tv:4.1f}s gen={tg:5.1f}s trn={tt:4.1f}s({len(gcda)} gcda) use={tu:5.1f}s text={int(sz)/1e6:.2f}MB", flush=True)
    return sim / "tb_g6lc_apu_vgtop"

print("=== Round 2B: PGO + Lua + LTO + MT on ovh_calltorch ===", flush=True)
base_nopgo = RUNDIR / "builds/base/sim/tb_g6lc_apu_vgtop"
w0, _ = bench_arm("r0_base_nopgo", base_nopgo)

opt_vlt_flags = ["--x-initial", "fast", "--inline-mult", "500", "--output-split-cfuncs", "2000"]
opt_cxx = "-march=native -DVL_SIMD_PREFER_512 -fno-semantic-interposition"

results = [("r0_base_nopgo", w0)]

# 1. Baseline + PGO (shows PGO alone without split_var/x-initial/inlm500/Lua)
b = build_pgo_arm("r2b_base_pgo", [], SRC / "verif/tb/apu/apu_exec.vlt", use_lua=False, use_lto=False)
if b: results.append(("r2b_base_pgo", bench_arm("r2b_base_pgo", b)[0]))

# 2. Full single-thread optimized + Lua + PGO
b = build_pgo_arm("r2b_opt_pgo", opt_vlt_flags, SPLIT_VLT, cxx_flags=opt_cxx, use_lua=True, use_lto=False)
if b:
    results.append(("r2b_opt_pgo", bench_arm("r2b_opt_pgo", b)[0]))
    results.append(("r2b_opt_pgo(+noasrt)", bench_arm("r2b_opt_pgo(+noasrt)", b, ("+verilator+noassert",))[0]))

# 3. Full single-thread optimized + Lua + PGO + LTO
b = build_pgo_arm("r2b_opt_pgo_lto", opt_vlt_flags, SPLIT_VLT, cxx_flags=opt_cxx, use_lua=True, use_lto=True)
if b:
    results.append(("r2b_opt_pgo_lto", bench_arm("r2b_opt_pgo_lto", b)[0]))

# 4. MT2 + Full optimized + Lua + PGO
b = build_pgo_arm("r2b_opt_mt2_pgo", [*opt_vlt_flags, "--threads", "2"], SPLIT_VLT, cxx_flags=opt_cxx, use_lua=True, use_lto=False)
if b:
    results.append(("r2b_opt_mt2_pgo", bench_arm("r2b_opt_mt2_pgo", b)[0]))

# 5. MT4 + Full optimized + Lua + PGO
b = build_pgo_arm("r2b_opt_mt4_pgo", [*opt_vlt_flags, "--threads", "4"], SPLIT_VLT, cxx_flags=opt_cxx, use_lua=True, use_lto=False)
if b:
    results.append(("r2b_opt_mt4_pgo", bench_arm("r2b_opt_mt4_pgo", b)[0]))

print("\n=== Round 2B Summary (wall cycles/s vs r0_base_nopgo) ===")
for name, wps in results:
    print(f"  {name:24s}: {wps:9,.0f} cyc/s  ({wps/w0:5.2f}x, {(wps/w0-1)*100:+6.1f}%)")
