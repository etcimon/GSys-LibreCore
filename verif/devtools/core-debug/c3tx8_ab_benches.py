#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""C3 A/B: MemTidWidth=2 (base2-lat80) vs =3 (tx8-lat80) across a focused bench set.

Compiles multicore .S benches once, runs each on both Verilator models at
DramLatency=80, and reports ipc + the WT-dcache mem-line counters
(rtab_full / wbuf_full / dmiss / mshr_occ / ldbuf_full) plus SUCCESS.
"""
import os
import re
import subprocess
import time
from pathlib import Path

WORK = Path(os.environ.get("TX_AB_WORK", "/tmp/c3tx8/ab"))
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
    "B2": os.environ.get("B2_MODEL", "/opt/testharness/work/work-ver-hyp8-base2-lat80/Variane_testharness"),
    "TX8": os.environ.get("TX8_MODEL", "/opt/testharness/work/work-ver-hyp8-tx8-lat80/Variane_testharness"),
}

BENCHES = [
    ("st_newline",  "mc_store_load_new_line.S", 500000),
    ("multi_write", "mc_multi_writer_line.S",   600000),
    ("l2_wr_rd",    "mc_l2_write_read.S",       600000),
    ("chase",       "mc_chase.S",               600000),
    ("l2_hot_scan", "mini_l2_hot_scan.S",       600000),
    ("depchain",    "mc_depchain.S",            400000),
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
    cmd = [GCC, *GCC_FLAGS, "-T", str(LD), str(src), "-o", str(out)]
    r = subprocess.run(cmd, capture_output=True, text=True)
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
        subprocess.run(cmd, stdout=fh, stderr=subprocess.STDOUT, timeout=1800)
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
            log(f"  {name:12s} {mname:4s} ipc={d.get('ipc')} rtab={d.get('rtab_full')} "
                f"wbuf={d.get('wbuf_full')} dmiss={d.get('dmiss')} succ={d.get('succ')} "
                f"bcap={d.get('bcap')} wall={d['wall']}s")
        results[name] = row

    print("\n===== A/B SUMMARY (lat=80) =====")
    hdr = f"{'bench':12s} {'metric':10s} {'B2(tx=4)':>12s} {'TX8(tx=8)':>12s} {'delta':>10s}"
    print(hdr)
    print("-" * len(hdr))
    for name, row in results.items():
        b, t = row.get("B2", {}), row.get("TX8", {})
        for key, lbl in [("ipc", "ipc"), ("rtab_full", "rtab_full"), ("wbuf_full", "wbuf_full"),
                         ("dmiss", "dmiss"), ("ldbuf_full", "ldbuf_full"), ("mem_viol", "mem_viol")]:
            bv, tv = b.get(key), t.get(key)
            if bv is None or tv is None:
                continue
            delta = f"{(tv-bv)/bv*100:+.1f}%" if bv else ("n/a" if tv == bv else "inf")
            print(f"{name:12s} {lbl:10s} {bv:>12} {tv:>12} {delta:>10s}")
        bs, ts = b.get("succ"), t.get("succ")
        flag = "" if (bs == ts) else "  <-- MISMATCH"
        print(f"{name:12s} {'SUCCESS':10s} {str(bs):>12s} {str(ts):>12s} {'':>10s}{flag}")
        print("-" * len(hdr))
    (WORK / "AB_RESULTS.txt").write_text(str(results))
    log("done ->", WORK / "AB_RESULTS.txt")


if __name__ == "__main__":
    main()
