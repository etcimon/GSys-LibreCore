#!/usr/bin/env python3
"""Remote Round 2A A/B matrix on ovh_calltorch:
1. Check why arm5_split_noasrt cycle count differed from arm2_split_xinit
2. perf record top hotspots on arm2_split_xinit (post-split_var!)
3. Test --inline-mult 500 / 100 / -fno-inline / --output-split-cfuncs 2000
4. Test OPT_FAST=-O2, OPT_FAST=-Os, and -fno-semantic-interposition on arm2's C++
5. Test -DVL_SIMD_PREFER_512 vs without it on Zen 4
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
ENV = dict(os.environ)
ENV["PATH"] = f"/opt/testharness/toolchains/gcc-16.2.0-znver4/bin:/opt/testharness/toolchains/lua-5.4.7/bin:{ENV['PATH']}"
ENV["VERILATOR_ROOT"] = str(VLT / "runtime")
ENV["CVA6_REPO_DIR"] = str(SRC)
ENV["CCACHE_DIR"] = "/opt/testharness/cache/ccache"
ENV["VERILATOR_UNROLL_COUNT"] = "256"
ENV["VERILATOR_UNROLL_STMTS"] = "131072"
ENV["VERILATOR_UNROLL_ROLL_NARROW"] = "0"

print("=== 1. Check arm5_split_noasrt per-session cycle delta vs arm2_split_xinit ===", flush=True)
for v in COHORT:
    xok = ["+xf_ok"] if v.startswith("ue_cpos_") else []
    cs = {}
    for arm in ("arm2_split_xinit", "arm5_split_noasrt"):
        b = RUNDIR / "builds" / arm / "sim/tb_g6lc_apu_vgtop"
        out = subprocess.run([str(b), f"+vec={v}", *xok], cwd=str(SRC / "verif/tb/apu"),
                             capture_output=True, text=True).stdout
        m = re.findall(r"PASS tb_g6lc_apu_vgtop.*", out)
        cs[arm] = m[-1] if m else "FAIL"
    if cs["arm2_split_xinit"] != cs["arm5_split_noasrt"]:
        print(f"  DIFF {v}:")
        print(f"    arm2: {cs['arm2_split_xinit']}")
        print(f"    arm5: {cs['arm5_split_noasrt']}")
    else:
        print(f"  SAME {v}: {cs['arm2_split_xinit']}")

print("\n=== 2. perf record hotspots on arm2_split_xinit (post-split_var!) ===", flush=True)
arm2_bin = RUNDIR / "builds/arm2_split_xinit/sim/tb_g6lc_apu_vgtop"
pd = RUNDIR / "builds/arm2_split_xinit/perf_xfer.data"
subprocess.run(["perf", "record", "-q", "-o", str(pd), "-e", "cycles:u", "--",
                str(arm2_bin), "+vec=ue_cpos_xfer_big_1", "+xf_ok"],
               cwd=str(SRC / "verif/tb/apu"), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
pr = subprocess.run(["perf", "report", "-i", str(pd), "--stdio", "--no-children", "--percent-limit", "0.2"],
                    capture_output=True, text=True).stdout
groups = defaultdict(float)
top_syms = []
for ln in pr.splitlines():
    m = re.match(r"\s*([\d.]+)%\s+\S+\s+\S+\s+\[.\]\s+(.*)", ln)
    if not m: continue
    pct, sym = float(m.group(1)), m.group(2)
    top_syms.append((pct, sym))
    if "fpnew_divsqrt" in sym: g = "fpnew_divsqrt"
    elif "fpnew_cast_multi" in sym: g = "fpnew_cast_multi"
    elif "fpnew_fma" in sym: g = "fpnew_fma"
    elif "fpnew_noncomp" in sym: g = "fpnew_noncomp"
    elif "vndec" in sym: g = "g6lc_apu_vndec"
    elif "tc_sram" in sym: g = "tc_sram"
    elif "_eval_triggers" in sym: g = "_eval_triggers__act"
    elif "_eval_nba" in sym: g = "_eval_nba"
    elif "_eval(" in sym: g = "_eval"
    elif "_nba_sequent__TOP__" in sym: g = "root::_nba_sequent__TOP__*"
    else: g = "other: " + sym[:40]
    groups[g] += pct
for g, v in sorted(groups.items(), key=lambda kv: -kv[1])[:15]:
    print(f"  {v:6.2f}%  {g}")
print("  Top 15 individual symbols:")
for pct, sym in top_syms[:15]:
    print(f"    {pct:5.2f}%  {sym[:120]}")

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
        "perf", "stat", "-e", "cycles:u,instructions:u,L1-icache-load-misses:u,L1-dcache-load-misses:u",
        "--", str(binary), "+vec=ue_cpos_xfer_big_1", "+xf_ok"
    ], cwd=str(SRC / "verif/tb/apu"), capture_output=True, text=True).stderr
    def gp(ev):
        m = re.search(rf"([\d,]+)\s+{ev}", ps)
        return int(m.group(1).replace(",", "")) if m else 0
    cyc_u = gp("cycles:u"); ins_u = gp("instructions:u")
    i1 = gp("L1-icache-load-misses"); d1 = gp("L1-dcache-load-misses")
    ipc = ins_u / cyc_u if cyc_u else 0.0
    print(f"  BENCH {name:18s}: pass={len(COHORT)-fails}/{len(COHORT)} cyc={tot_c:,d} "
          f"wall={tot_wall:5.2f}s ({tot_c/tot_wall:7,.0f} cyc/s) | "
          f"Ir/c={ins_u/720785:,.0f} IPC={ipc:.2f} I1/c={i1/720785:.0f} D1/c={d1/720785:.0f}", flush=True)
    return tot_c / tot_wall

def build_vlt_arm(name, vlt_extra, cxx_flags="-march=native -DVL_SIMD_PREFER_512", opt_fast="-O3", opt_slow="-O2"):
    out = RUNDIR / "builds" / name
    sim = out / "sim"
    if sim.exists(): shutil.rmtree(sim)
    sim.mkdir(parents=True)
    cmd = [
        str(VLT / "bin/verilator_bin"), "--cc", "--exe", "--main", "--timing", "--assert", "-Wall",
        "--unroll-count", "256", "--unroll-stmts", "131072", "--stats",
        "--x-initial", "fast",
        "-CFLAGS", cxx_flags,
        "-MAKEFLAGS", f"OPT_FAST={opt_fast} OPT_SLOW={opt_slow} OPT_GLOBAL=-O2",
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
        print(f"[{name}] VERILATE FAIL: {(p.stdout+p.stderr)[-600:]}", flush=True); return None
    tv = time.time() - t0
    p2 = subprocess.run(["make", "-C", str(sim), "-f", "Vtb_g6lc_apu_vgtop.mk", "-j12",
                         "CXX=ccache g++", "LINK=g++",
                         f"OPT_FAST={opt_fast}", f"OPT_SLOW={opt_slow}", "OPT_GLOBAL=-O2"],
                        env=ENV, capture_output=True, text=True)
    if p2.returncode != 0:
        print(f"[{name}] BUILD FAIL: {(p2.stdout+p2.stderr)[-600:]}", flush=True); return None
    tb = time.time() - t0 - tv
    sz = subprocess.check_output(["size", str(sim / "tb_g6lc_apu_vgtop")], text=True).splitlines()[1].split()[0]
    print(f"[{name:18s}] verilate={tv:4.1f}s build={tb:5.1f}s text={int(sz)/1e6:.2f}MB", flush=True)
    return sim / "tb_g6lc_apu_vgtop"

def recompile_arm2(name, cxx_extra, opt_fast="-O3", opt_slow="-O1", opt_global="-O2"):
    out = RUNDIR / "builds" / name
    sim = out / "sim"
    if sim.exists(): shutil.rmtree(sim)
    shutil.copytree(RUNDIR / "builds/arm2_split_xinit/sim", sim,
                    ignore=shutil.ignore_patterns("*.o", "*.a", "*.d", "tb_g6lc_apu_vgtop"))
    t0 = time.time()
    p = subprocess.run(["make", "-C", str(sim), "-f", "Vtb_g6lc_apu_vgtop.mk", "-j12",
                        "CXX=ccache g++", "LINK=g++",
                        f"USER_CPPFLAGS={cxx_extra}",
                        f"OPT_FAST={opt_fast}", f"OPT_SLOW={opt_slow}", f"OPT_GLOBAL={opt_global}"],
                       env=ENV, capture_output=True, text=True)
    if p.returncode != 0:
        print(f"[{name}] RECOMPILE FAIL: {(p.stdout+p.stderr)[-600:]}", flush=True); return None
    tb = time.time() - t0
    sz = subprocess.check_output(["size", str(sim / "tb_g6lc_apu_vgtop")], text=True).splitlines()[1].split()[0]
    print(f"[{name:18s}] recompile={tb:5.1f}s text={int(sz)/1e6:.2f}MB", flush=True)
    return sim / "tb_g6lc_apu_vgtop"

print("\n=== 3. Round 2A: Inline/Split/OPT_FAST/SIMD experiments ===", flush=True)
ref = bench_arm("arm2_ref", arm2_bin)
res = [("arm2_ref", ref)]

# Fast recompiles of arm2 first
for name, cxx_extra, of in [
    ("arm6_optO2",     "-march=native -DVL_SIMD_PREFER_512", "-O2"),
    ("arm7_optOs",     "-march=native -DVL_SIMD_PREFER_512", "-Os"),
    ("arm8_O3_no512",  "-march=native",                      "-O3"),
    ("arm9_O2_fni",    "-march=native -DVL_SIMD_PREFER_512 -fno-semantic-interposition", "-O2"),
]:
    b = recompile_arm2(name, cxx_extra, opt_fast=of)
    if b: res.append((name, bench_arm(name, b)))

# Verilator inline/split variants
for name, extra in [
    ("arm10_inlm500",  ["--inline-mult", "500"]),
    ("arm11_noinline", ["-fno-inline"]),
    ("arm12_splitcf2k",["--output-split-cfuncs", "2000"]),
]:
    b = build_vlt_arm(name, extra)
    if b: res.append((name, bench_arm(name, b)))

print("\n=== Round 2A Summary (vs arm2_ref) ===")
for name, wps in res:
    print(f"  {name:20s}: {wps:9,.0f} cyc/s  ({wps/ref:5.2f}x vs arm2, {(wps/ref-1)*100:+6.1f}%)")
