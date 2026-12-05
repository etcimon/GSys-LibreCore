#!/usr/bin/env python3
"""Remote Round 1 A/B matrix on ovh_calltorch (Zen 4, GCC 16.2.0, -j12).
Tests:
  arm0_base         : existing baseline binary (re-measured in same loop for apples-to-apples)
  arm1_split        : + split_var for lzc & fpnew_* UNOPTFLAT signals
  arm2_split_xinit  : arm1 + --x-initial fast
  arm3_split_O3     : arm2 + Verilator -O3 (max inline)
  arm4_split_mt2    : arm2 + --threads 2
  arm5_split_noasrt : arm2 + --no-assert (ceiling for assertion + __Vsampled tax)
"""
import subprocess, re, time, os, sys, shutil
from pathlib import Path

RUNDIR = Path("/opt/testharness/runs/apu-opt-ab")
SRC = RUNDIR / "source"
VLT = Path("/opt/testharness/toolchains/verilator-v5.008-g6lc-clkskip")
COHORT = [
    "ue_cpos_imm_copy_1",
    "ue_gpos_fsubocopy_1",
    "ue_cpos_math450_1",
    "ue_gpos_mrt8_1",
    "ue_cpos_xfer_big_1",
    "ue_gpos_tri_1",
]

# Create split_var augmented apu_exec.vlt in RUNDIR
split_vlt = RUNDIR / "apu_exec_split.vlt"
base_vlt = (SRC / "verif/tb/apu/apu_exec.vlt").read_text()
split_additions = """
// Eliminate false UNOPTFLAT combinational loops in lzc and cvfpu ready chains
// (same proven split_var seam as build-platform/scripts/verilator-split-loops.vlt).
split_var -module "lzc"                   -var "index_nodes"
split_var -module "lzc"                   -var "sel_nodes"
split_var -module "lzc"                   -var "in_tmp"
split_var -module "fpnew_fma"             -var "inp_pipe_ready"
split_var -module "fpnew_fma"             -var "mid_pipe_ready"
split_var -module "fpnew_fma"             -var "out_pipe_ready"
split_var -module "fpnew_fma"             -var "regular_status"
split_var -module "fpnew_divsqrt_th_32"   -var "inp_pipe_ready"
split_var -module "fpnew_divsqrt_th_32"   -var "out_pipe_ready"
split_var -module "fpnew_cast_multi"      -var "inp_pipe_ready"
split_var -module "fpnew_cast_multi"      -var "mid_pipe_ready"
split_var -module "fpnew_cast_multi"      -var "fp_regular_status"
split_var -module "fpnew_noncomp"         -var "inp_pipe_ready"
"""
split_vlt.write_text(base_vlt + split_additions)

ENV = dict(os.environ)
ENV["PATH"] = f"/opt/testharness/toolchains/gcc-16.2.0-znver4/bin:/opt/testharness/toolchains/lua-5.4.7/bin:{ENV['PATH']}"
ENV["VERILATOR_ROOT"] = str(VLT / "runtime")
ENV["CVA6_REPO_DIR"] = str(SRC)
ENV["CCACHE_DIR"] = "/opt/testharness/cache/ccache"
ENV["VERILATOR_UNROLL_COUNT"] = "256"
ENV["VERILATOR_UNROLL_STMTS"] = "131072"
ENV["VERILATOR_UNROLL_ROLL_NARROW"] = "0"

def build_arm(name, vlt_extra, exec_vlt_path, cxx_flags="-march=native -DVL_SIMD_PREFER_512",
              opt_fast="-O3", opt_slow="-O2", opt_global="-O2", use_assert=True):
    out = RUNDIR / "builds" / name
    sim = out / "sim"
    if sim.exists():
        shutil.rmtree(sim)
    sim.mkdir(parents=True)
    cmd = [
        str(VLT / "bin/verilator_bin"), "--cc", "--exe", "--main", "--timing",
        "--assert" if use_assert else "--no-assert",
        "-Wall",
        "--unroll-count", "256", "--unroll-stmts", "131072", "--stats",
        "-CFLAGS", cxx_flags,
        "-MAKEFLAGS", f"OPT_FAST={opt_fast} OPT_SLOW={opt_slow} OPT_GLOBAL={opt_global}",
        *vlt_extra,
        "-Wno-TIMESCALEMOD", "-Wno-UNUSED", "-Wno-WIDTHEXPAND", "-Wno-WIDTHTRUNC",
        "-Wno-BLKSEQ", "-Wno-SYNCASYNCNET", "-Wno-DECLFILENAME", "-Wno-PINCONNECTEMPTY",
        "-Wno-SPLITVAR",
        str(SRC / "verif/tb/apu/apu_axi.vlt"), str(exec_vlt_path),
        "-f", str(SRC / "corev_apu/apu/Flist.apu_vgtop"),
        str(SRC / "verif/tb/apu/tb_apu_mp_mem.sv"),
        str(SRC / "verif/tb/apu/tb_g6lc_apu_vgtop.sv"),
        "--top-module", "tb_g6lc_apu_vgtop",
        "-Mdir", str(sim), "-o", "tb_g6lc_apu_vgtop",
    ]
    t0 = time.time()
    p = subprocess.run(cmd, env=ENV, capture_output=True, text=True)
    (out / "verilate.log").write_text(p.stdout + "\n" + p.stderr)
    if p.returncode != 0:
        print(f"[{name}] VERILATE FAILED rc={p.returncode}")
        print((p.stdout + "\n" + p.stderr)[-1200:])
        return None
    tv = time.time() - t0
    mcmd = [
        "make", "-C", str(sim), "-f", "Vtb_g6lc_apu_vgtop.mk", "-j12",
        "CXX=ccache g++", "LINK=g++",
        f"OPT_FAST={opt_fast}", f"OPT_SLOW={opt_slow}", f"OPT_GLOBAL={opt_global}",
    ]
    p2 = subprocess.run(mcmd, env=ENV, capture_output=True, text=True)
    (out / "build.log").write_text(p2.stdout + "\n" + p2.stderr)
    if p2.returncode != 0:
        print(f"[{name}] BUILD FAILED rc={p2.returncode}")
        print((p2.stdout + "\n" + p2.stderr)[-1200:])
        return None
    tb = time.time() - t0 - tv
    # Parse key stats
    st = (sim / "Vtb_g6lc_apu_vgtop__stats.txt").read_text(errors="replace")
    def gstat(pat):
        m = re.search(pat, st)
        return m.group(1) if m else "-"
    hyb = gstat(r"Scheduling, size of class: hybrid\s+(\d+)")
    act = gstat(r"Scheduling, size of region: Active\s+(\d+)")
    nba = gstat(r"Scheduling, size of region: NBA\s+(\d+)")
    unopt = gstat(r"Warnings, Suppressed UNOPTFLAT\s+(\d+)")
    spl = gstat(r"SplitVar, Split packed variables\s+(\d+)")
    sz = subprocess.check_output(["size", str(sim / "tb_g6lc_apu_vgtop")], text=True).splitlines()[1].split()[0]
    print(f"[{name:18s}] verilate={tv:4.1f}s build={tb:5.1f}s text={int(sz)/1e6:.2f}MB unopt={unopt} split={spl} hybrid={hyb} act={act} nba={nba}", flush=True)
    return sim / "tb_g6lc_apu_vgtop"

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
            fails += 1
            continue
        c = int(cs[-1])
        cpu = float(ts[-1][0]) + float(ts[-1][1])
        tot_c += c; tot_wall += dt; tot_cpu += cpu
    # perf stat on ue_cpos_xfer_big_1
    ps = subprocess.run([
        "perf", "stat", "-e", "cycles:u,instructions:u,L1-icache-load-misses:u,L1-dcache-load-misses:u",
        "--", str(binary), "+vec=ue_cpos_xfer_big_1", "+xf_ok", *extra_args
    ], cwd=str(SRC / "verif/tb/apu"), capture_output=True, text=True).stderr
    def gp(ev):
        m = re.search(rf"([\d,]+)\s+{ev}", ps)
        return int(m.group(1).replace(",", "")) if m else 0
    cyc_u = gp("cycles:u"); ins_u = gp("instructions:u")
    i1 = gp("L1-icache-load-misses"); d1 = gp("L1-dcache-load-misses")
    ipc = ins_u / cyc_u if cyc_u else 0.0
    print(f"  BENCH {name:18s}: pass={len(COHORT)-fails}/{len(COHORT)} cyc={tot_c:,d} "
          f"wall={tot_wall:5.2f}s ({tot_c/tot_wall:7,.0f} cyc/s) cpu={tot_cpu:5.2f}s ({tot_c/tot_cpu:7,.0f} cyc/s) | "
          f"xfer Ir/c={ins_u/720785:,.0f} IPC={ipc:.2f} I1/c={i1/720785:.0f} D1/c={d1/720785:.0f}", flush=True)
    return tot_c / tot_wall

print("=== Round 1 Remote A/B Matrix ===", flush=True)
base_bin = RUNDIR / "builds/base/sim/tb_g6lc_apu_vgtop"
base_wps = bench_arm("arm0_base", base_bin)

arms = [
    ("arm1_split",       [],                                  split_vlt, True),
    ("arm2_split_xinit", ["--x-initial", "fast"],             split_vlt, True),
    ("arm3_split_O3",    ["-O3", "--x-initial", "fast"],      split_vlt, True),
    ("arm4_split_mt2",   ["--x-initial", "fast", "--threads", "2"], split_vlt, True),
    ("arm5_split_noasrt",["--x-initial", "fast"],             split_vlt, False),
]
results = [("arm0_base", base_wps)]
for name, extra, vltp, use_asrt in arms:
    b = build_arm(name, extra, vltp, use_assert=use_asrt)
    if b:
        wps = bench_arm(name, b)
        results.append((name, wps))

print("\n=== Round 1 Summary (wall cycles/s vs arm0_base) ===")
for name, wps in results:
    print(f"  {name:20s}: {wps:9,.0f} cyc/s  ({wps/base_wps:5.2f}x, {(wps/base_wps-1)*100:+6.1f}%)")
