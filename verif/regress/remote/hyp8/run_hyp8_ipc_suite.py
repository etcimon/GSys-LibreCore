#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Unified remote hyp8 correctness-smoke + IPC benchmark suite runner.

Replaces ad-hoc scratch scripts (run_core_ipc_suite.py, wait_scalar_and_bench.py,
wait_mc_and_bench.py) with a single parameterized runner invoked via
remote-testharness.sh:

  Environment knobs:
    IPC_BUILD_TAG   : build run tag under /opt/testharness/runs/<tag> (required)
    IPC_SUITE_MODE  : scalar | mc | core-only (default: auto-detected from tag)
    IPC_WAIT_BUILD  : 1 (default) to poll results.json until build finishes, else 0
    IPC_BUILD_WAIT_S: max seconds to wait for build completion (default: 7200)
"""
import json
import os
import re
import subprocess
import time
from pathlib import Path

RUNS = Path("/opt/testharness/runs")
RISCV = os.environ.get(
    "RISCV_TOOLCHAIN", "/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3"
)
GCC = f"{RISCV}/bin/riscv-none-elf-gcc"
NM = f"{RISCV}/bin/riscv-none-elf-nm"
GCC_FLAGS = [
    "-march=rv64imafdc_zicsr_zifencei_zba_zbb_zbs_zicond",
    "-mabi=lp64d",
    "-mcmodel=medany",
    "-O2",
    "-nostdlib",
    "-nostartfiles",
]

SCALAR_SMOKES = [
    "h34_shift_dep",
    "h33_st_fwd",
    "hyp8_branch_cancel",
    "hyp8_csr_flush_skip",
    "hyp8_amo_store_order",
    "hyp8_amo_ready_order",
    "hyp8_h35_subword",
    "hyp8_pointer_merge",
    "hyp8_h37_ldst_viol_strlen",
    "hyp8_h38_zbb_zero",
    "hyp8_sv39_load",
    "hyp8_zkn_kat",
    "hyp8_ghost_commit",
    "hyp8_amocas",
    "hyp8_zicclsm",
]

MC_SMOKES = [
    "h34_shift_dep",
    "h33_st_fwd",
    "hyp8_branch_cancel",
    "hyp8_csr_flush_skip",
    "hyp8_zkn_kat",
    "hyp8_zicclsm",
]

CORE_IPC_BENCH = [
    ("mc_nopshort", "mc_nopshort.S", "ITER=2000", 300000, True),
    ("mc_nopstream2", "mc_nopstream2.S", "ITER=300", 300000, True),
    ("mc_nopstream4", "mc_nopstream4.S", "ITER=300", 300000, True),
    ("mc_aluind", "mc_aluind.S", "ITER=1000", 300000, True),
    ("mc_aluunroll", "mc_aluunroll.S", "ITER=400", 300000, True),
    ("mc_aluflat", "mc_aluflat.S", "ITER=100", 300000, True),
    ("mc_depchain", "mc_depchain.S", "ITER=400", 300000, True),
    ("mc_branchy", "mc_branchy.S", "ITER=500", 300000, True),
    ("mc_loadhit", "mc_loadhit.S", "ITER=200", 300000, True),
]

MC_EXTRA_BENCH = [
    ("zacas_amocas_d", "zacas_amocas_d.S", "", 500000, True),
    ("mc_l2_write_read", "mc_l2_write_read.S", "ITER=1 BUF_BYTES=65536", 600000, True),
    ("st_stream", "st_stream.S", "", 150000, False),
]

BASELINE = {
    "mc_nopshort": (46829, 24017, 0.5129),
    "mc_nopstream2": (35099, 60617, 1.7270),
    "mc_aluind": (21986, 10019, 0.4557),
    "mc_aluunroll": (19244, 13619, 0.7077),
    "mc_aluflat": (23508, 20219, 0.8601),
    "mc_depchain": (29637, 4019, 0.1356),
    "st_stream": (149986, 7380, 0.0492),
    "mc_l2_write_read": (174924, 11291, 0.0645),
}


def log(*args):
    print(f"[{time.strftime('%H:%M:%S')}]", *args, flush=True)


def wait_for_model(out_build: Path, model: Path, max_wait: int):
    rj = out_build / "results.json"
    t0 = time.time()
    while time.time() - t0 < max_wait:
        if rj.is_file():
            try:
                d = json.loads(rj.read_text())
                st = d.get("status", "")
            except Exception:
                d, st = {}, "unreadable"
            if model.is_file() and st in {"ok", "build_complete"}:
                log(f"Model ready: {model} status={st}")
                return True, d
            if st and st not in {"started", "running", "building", "unreadable"}:
                log(f"Terminal build status without model: {st}")
                return False, d
        else:
            bh = out_build / "model" / "build.log"
            if not bh.is_file():
                bh = out_build / "build-harness.log"
            sz = bh.stat().st_size if bh.is_file() else 0
            objs = (
                len(list((out_build / "model").glob("*.o")))
                if (out_build / "model").is_dir()
                else 0
            )
            log(f"Waiting on {out_build.parent.name}: build-log={sz}B objs={objs}")
        time.sleep(20)
    return False, {"status": "timeout"}


def tohost_of(elf: Path) -> str:
    syms = subprocess.check_output([NM, "-n", str(elf)], text=True)
    th = [line for line in syms.splitlines() if line.endswith(" tohost")]
    return "0x" + format(int(th[0].split()[0], 16), "x") if th else "0x80001000"


def run_elf(model: Path, elf: Path, logf: Path, maxcyc: int):
    th = tohost_of(elf)
    cmd = [
        str(model),
        f"+tohost_addr={th}",
        "+debug_disable",
        f"+max-cycles={maxcyc}",
        "+cycle-count",
        "+stall_census",
        "+core_notrace",
        "+rvfi_notrace",
        str(elf),
    ]
    t0 = time.time()
    with logf.open("w") as fh:
        proc = subprocess.run(cmd, stdout=fh, stderr=subprocess.STDOUT, timeout=1800)
    wall = time.time() - t0
    txt = logf.read_text(errors="replace")
    pe = re.search(r"program exit code (\d+)", txt)
    succ = bool(re.search(r"\*\*\* SUCCESS \*\*\*", txt))
    bcap = "cycle budget reached" in txt
    cyc_m = re.search(r"\*\*\* (?:SUCCESS|FAILED) \*\*\*.*after (\d+) cycles", txt)
    return (
        proc.returncode,
        (int(pe.group(1)) if pe else None),
        succ,
        bcap,
        (int(cyc_m.group(1)) if cyc_m else None),
        wall,
        txt,
    )


def parse_census(txt: str) -> dict:
    rec = {}
    c0 = re.findall(
        r"\[stall-census\] final cyc=(\d+) hart=0 ret=(\d+) ack_cyc=(\d+) ack_full=(\d+) ipc=([\d.]+) \| ([^\n]+?) at=TOP\.\S*gen_core\[0\]",
        txt,
    )
    if not c0:
        c0 = re.findall(
            r"\[stall-census\] final cyc=(\d+) hart=0 ret=(\d+) ack_cyc=(\d+) ack_full=(\d+) ipc=([\d.]+) \| ([^\n]+)",
            txt,
        )
    if c0:
        cyc, ret, ackc, ackf, _ipc, rest = c0[0]
        rec.update(
            {
                "cyc": int(cyc),
                "ret": int(ret),
                "ack_cyc": int(ackc),
                "ack_full": int(ackf),
                "ipc": round(int(ret) / max(1, int(cyc)), 4),
                "sc": rest,
            }
        )
    cm = re.findall(r"\[stall-census\] final cyc=\d+ mem: ([^\n]+)", txt)
    fe = re.findall(r"\[fe-supply\] FINAL ([^\n]+)", txt)
    dp = re.findall(r"\[disp-supply\] FINAL ([^\n]+)", txt)
    mc = re.findall(r"\*\*\* \[mc_cache\] ([^\n]+)", txt)
    hb = re.findall(r"\*\*\* \[mc_hub\] ([^\n]+)", txt)
    lat = re.search(r"dram_latency=(\d+)", txt)
    if cm:
        rec["mem"] = cm[0]
    if fe:
        rec["fe"] = fe[0]
    if dp:
        rec["disp"] = dp[0]
    if mc:
        rec["mc_cache"] = mc[-1]
    if hb:
        rec["mc_hub"] = hb[-1]
    if lat:
        rec["dram_latency"] = int(lat.group(1))
    return rec


def main():
    tag = os.environ.get("IPC_BUILD_TAG", "").strip()
    if not tag:
        raise SystemExit("IPC_BUILD_TAG is required")
    mode = os.environ.get("IPC_SUITE_MODE", "").strip()
    if not mode:
        mode = "mc" if "mc" in tag else "scalar"
    wait_build = os.environ.get("IPC_WAIT_BUILD", "1") != "0"
    max_wait = int(os.environ.get("IPC_BUILD_WAIT_S", "7200"))

    out = Path(os.environ["TH_OUT_DIR"])
    out.mkdir(parents=True, exist_ok=True)
    out_build = RUNS / tag / "output"
    model = out_build / "model" / "Variane_testharness"

    if wait_build:
        ok, bres = wait_for_model(out_build, model, max_wait)
        if not ok:
            print("BUILD FAILED:", json.dumps(bres, indent=2)[:2000], flush=True)
            for lf in ["lint-mc.log", "build-harness.log", "model/build.log"]:
                p = out_build / lf
                if p.is_file():
                    print(f"=== {lf} tail ===\n" + p.read_text(errors="replace")[-2500:], flush=True)
            raise SystemExit(1)
    elif not model.is_file():
        raise SystemExit(f"Model binary missing: {model}")

    smoke_res = []
    if mode in {"scalar", "mc"}:
        smokes = MC_SMOKES if mode == "mc" else SCALAR_SMOKES
        log(f"=== Phase 1: Correctness Smokes ({mode}, {len(smokes)} tests) on {tag} ===")
        for s in smokes:
            elf = out_build / "inputs" / f"{s}.elf"
            if not elf.is_file():
                log(f"  [SKIP] {s} (no prebuilt {elf.name})")
                continue
            rc, pe, succ, bcap, cyc, wall, _ = run_elf(model, elf, out / f"smoke_{s}.log", 200000)
            ok_s = (pe == 0) and (not bcap) and ((rc in {0, 125}) if mode == "mc" else (succ and rc == 0))
            smoke_res.append(
                {"name": s, "pass": ok_s, "rc": rc, "exit": pe, "cyc": cyc, "wall_s": round(wall, 2)}
            )
            log(f"  [{'PASS' if ok_s else 'FAIL'}] {s:26s} cyc={cyc} wall={wall:.2f}s exit={pe} rc={rc}")

    bench_list = list(CORE_IPC_BENCH) + (MC_EXTRA_BENCH if mode == "mc" else [])
    log(f"=== Phase 2: Benchmark Suite ({mode}, {len(bench_list)} tests) on {tag} ===")
    data = Path(os.environ.get("TH_DATA_DIR", out / "data"))
    src_dir = data / "multicore"
    link_ld = data / "common" / "link_verilator.ld"
    elf_dir = out / "elf"
    elf_dir.mkdir(exist_ok=True)

    bench_res = []
    for name, src_name, defs, maxcyc, expect_tohost in bench_list:
        elf = elf_dir / f"{name}.elf"
        dlist = [f"-D{d}" for d in defs.split()] if defs else []
        cmd = [
            GCC,
            *GCC_FLAGS,
            "-I",
            str(data / "common"),
            "-I",
            str(src_dir),
            *dlist,
            "-T",
            str(link_ld),
            "-o",
            str(elf),
            str(src_dir / src_name),
        ]
        gr = subprocess.run(cmd, capture_output=True, text=True, cwd=src_dir)
        if gr.returncode != 0:
            log(f"  [GCC-FAIL] {name}: {gr.stderr[:250]}")
            continue
        rc, pe, succ, bcap, banner_cyc, wall, txt = run_elf(model, elf, out / f"{name}.log", maxcyc)
        cen = parse_census(txt)
        ok_b = (
            ((pe == 0) and (not bcap) and (rc in {0, 125}))
            if expect_tohost
            else (cen.get("ret", 0) > 0)
        )
        rec = {
            "name": name,
            "defs": defs,
            "pass": ok_b,
            "rc": rc,
            "exit": pe,
            "banner_cyc": banner_cyc,
            "wall_s": round(wall, 2),
            **cen,
        }
        if name in BASELINE and "ipc" in rec:
            _b_cyc, _b_ret, b_ipc = BASELINE[name]
            rec["speedup_vs_base"] = round(rec["ipc"] / b_ipc, 3)
        bench_res.append(rec)
        spd = f" ({rec['speedup_vs_base']}x vs base)" if "speedup_vs_base" in rec else ""
        lat_s = f" lat={rec['dram_latency']}" if "dram_latency" in rec else ""
        log(
            f"  [{'PASS' if ok_b else 'BUDGET/INFO'}] {name:16s} cyc={rec.get('cyc')} ret={rec.get('ret')} IPC={rec.get('ipc')}{spd}{lat_s}"
        )
        for k in ("sc", "fe", "disp", "mem", "mc_cache", "mc_hub"):
            if k in rec:
                print(f"    {k:8s}: {rec[k]}", flush=True)

    summary = {"tag": tag, "mode": mode, "smokes": smoke_res, "benchmarks": bench_res}
    (out / "ipc_suite_results.json").write_text(json.dumps(summary, indent=2))
    n_pass = sum(1 for s in smoke_res if s["pass"])
    log(f"=== COMPLETE: smokes={n_pass}/{len(smoke_res)} benchmarks={len(bench_res)} ===")


if __name__ == "__main__":
    main()
