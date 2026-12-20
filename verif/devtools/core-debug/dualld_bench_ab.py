#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Dual-load-ctrl 9-bench A/B regression: D1 (LoadPorts=1) vs DL (LoadPorts=2 + MshrDepth=4).

Correctness gate: every bench must reach *** SUCCESS *** with model_err=0 on BOTH
models. Perf signal: mshr_occ buckets >1 and ipc/cyc delta on read-streaming benches.
"""
import os
import re
import subprocess
import time
from pathlib import Path

WORK = Path(os.environ.get("AB_WORK", "/tmp/dualld/ab"))
WORK.mkdir(parents=True, exist_ok=True)
SRC = Path(os.environ.get("HYP8_MC_TEST_DIR", "/opt/testharness/repo/verif/tests/custom/multicore"))
LD = Path(os.environ.get("HYP8_LINK_LD", "/opt/testharness/repo/verif/tests/custom/common/link_verilator.ld"))
RISCV = os.environ.get("RISCV", "/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3")
GCC = f"{RISCV}/bin/riscv-none-elf-gcc"
NM = f"{RISCV}/bin/riscv-none-elf-nm"
GCC_FLAGS = ["-march=rv64imafdc_zicsr_zifencei_zba_zbb_zbs_zicond",
             "-mabi=lp64d", "-mcmodel=medany", "-O2",
             "-nostdlib", "-nostartfiles"]

MODELS = {
    "D1": os.environ.get("D1_MODEL", "/opt/testharness/runs/hyp8-dualldoff-wt-lat80/output/model/Variane_testharness"),
    "DL": os.environ.get("DL_MODEL", "/opt/testharness/runs/hyp8-kfix1-wt-lat80/output/model/Variane_testharness"),
}

BENCHES = [
    ("l3_stride",   "mc_l3_stride_scan.S",        800000),
    ("l2_hot",      "mini_l2_hot_scan.S",         700000),
    ("ifpf_d",      "ifpf_stream_data.S",         700000),
    ("l1_repeat",   "mc_l1_repeat.S",             500000),
    ("chase",       "mc_chase.S",                 500000),
    ("depchain",    "mc_depchain.S",              400000),
    ("l2_wr_rd",    "mc_l2_write_read.S",         600000),
    ("st_newline",  "mc_store_load_new_line.S",   500000),
    ("multi_write", "mc_multi_writer_line.S",     600000),
]


def log(*a):
    print(f"[{time.strftime('%H:%M:%S')}]", *a, flush=True)


def tohost_of(elf: Path) -> str:
    syms = subprocess.check_output([NM, "-n", str(elf)], text=True)
    th = [l for l in syms.splitlines() if l.endswith(" tohost")]
    return "0x" + format(int(th[0].split()[0], 16), "x") if th else "0x80001000"


def compile_bench(src_name: str, out: Path) -> bool:
    src = SRC / src_name
    if not src.is_file():
        log(f"  MISSING src {src_name}")
        return False
    r = subprocess.run([GCC, *GCC_FLAGS, "-T", str(LD), str(src), "-o", str(out)],
                       capture_output=True, text=True)
    if r.returncode != 0:
        log(f"  COMPILE FAIL {src_name}: {r.stderr[-400:]}")
        return False
    return True


def parse(txt: str) -> dict:
    d = {}
    m = re.search(r"ipc=([\d.]+)", txt)
    d["ipc"] = float(m.group(1)) if m else None
    m = re.search(r"final cyc=(\d+) hart=0 ret=(\d+)", txt)
    if m:
        d["cyc"], d["ret"] = int(m.group(1)), int(m.group(2))
    mm = re.search(r"mem: .*?dmiss=(\d+) dc_req=(\d+) dc_gnt=(\d+) mshr_occ\{[^}]*\}=\{([^}]*)\} mshr_full=(\d+) rtab_full=(\d+) wbuf_full=(\d+) ldbuf_full=(\d+) lu_replay=(\d+) mem_viol=(\d+)", txt)
    if mm:
        d.update(dmiss=int(mm.group(1)), dc_req=int(mm.group(2)), dc_gnt=int(mm.group(3)),
                 mshr=mm.group(4), mshr_full=int(mm.group(5)),
                 rtab_full=int(mm.group(6)), wbuf_full=int(mm.group(7)),
                 ldbuf_full=int(mm.group(8)), lu_replay=int(mm.group(9)), mem_viol=int(mm.group(10)))
    d["succ"] = bool(re.search(r"\*\*\* SUCCESS \*\*\*", txt))
    d["merr"] = len(re.findall(r"%Error", txt))
    d["bcap"] = "cycle budget reached" in txt
    return d


def run_model(model: str, elf: Path, maxcyc: int, tag: str) -> dict:
    th = tohost_of(elf)
    logf = WORK / f"{tag}.log"
    cmd = [model, f"+tohost_addr={th}", "+debug_disable",
           f"+max-cycles={maxcyc}", "+cycle-count", "+stall_census",
           "+core_notrace", "+rvfi_notrace", str(elf)]
    t0 = time.time()
    with logf.open("w") as fh:
        subprocess.run(cmd, stdout=fh, stderr=subprocess.STDOUT, timeout=2400)
    d = parse(logf.read_text(errors="replace"))
    d["wall"] = round(time.time() - t0, 1)
    return d


def main():
    results = {}
    for name, src, maxcyc in BENCHES:
        elf = WORK / f"{name}.elf"
        if not elf.is_file():
            if not compile_bench(src, elf):
                continue
        row = {"maxcyc": maxcyc}
        for mname, mpath in MODELS.items():
            if not Path(mpath).is_file():
                log(f"  MISSING model {mpath}")
                continue
            d = run_model(mpath, elf, maxcyc, f"{name}_{mname}")
            row[mname] = d
            log(f"  {name:12s} {mname:4s} ipc={d.get('ipc')} cyc={d.get('cyc')} dmiss={d.get('dmiss')} "
                f"mshr={d.get('mshr')} memviol={d.get('mem_viol')} merr={d.get('merr')} "
                f"succ={d.get('succ')} wall={d['wall']}s")
        results[name] = row

    print("\n===== DUAL-LOAD A/B (D1 serial vs DL dual-ctrl+depth4) =====")
    hdr = f"{'bench':12s} {'metric':10s} {'D1':>12s} {'DL':>12s} {'delta':>10s}"
    print(hdr)
    print("-" * len(hdr))
    bad = []
    for name, row in results.items():
        a, b = row.get("D1", {}), row.get("DL", {})
        if a.get("succ") != b.get("succ") or (b.get("merr") or 0) != 0:
            bad.append(name)
        for key, lbl in [("ipc", "ipc"), ("cyc", "cyc"), ("dmiss", "dmiss"),
                         ("mshr_full", "mshr_full"), ("mem_viol", "mem_viol"), ("ldbuf_full", "ldbuf_full")]:
            av, bv = a.get(key), b.get(key)
            if av is None or bv is None:
                continue
            delta = f"{(bv-av)/av*100:+.1f}%" if av else ("n/a" if bv == av else "inf")
            print(f"{name:12s} {lbl:10s} {av:>12} {bv:>12} {delta:>10s}")
        print(f"{name:12s} {'SUCCESS':10s} {str(a.get('succ')):>12s} {str(b.get('succ')):>12s}")
        print(f"{'':12s} {'mshr_occ':10s} {str(a.get('mshr')):>12s} {str(b.get('mshr')):>12s}")
        print("-" * len(hdr))
    print("CORRECTNESS FAILURES:", bad if bad else "none")
    (WORK / "DUALLD_RESULTS.txt").write_text(str(results))
    log("done ->", WORK / "DUALLD_RESULTS.txt")


if __name__ == "__main__":
    main()
