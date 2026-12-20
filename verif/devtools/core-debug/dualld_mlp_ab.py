#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Dual-load-ctrl read-MLP A/B on mc_readmlp.

Models (overridable via env D1_MODEL / D4_MODEL / DL_MODEL):
  D1  = serial ctrl + depth-1 MSHR  (baseline)
  D4  = depth-4 MSHR, single ctrl   (dormant — occupancy<=1)
  DL  = depth-4 MSHR + TWO load ctrls (WtDcacheLoadPorts=2)
"""
import os
import re
import subprocess
import sys
import time
from pathlib import Path

WORK = Path(os.environ.get("MLP_WORK", "/tmp/dualld/mlp"))
WORK.mkdir(parents=True, exist_ok=True)
ELF = Path(os.environ.get("MLP_ELF", str(WORK / "mc_readmlp.elf")))
LD = Path(os.environ.get("HYP8_LINK_LD", "/opt/testharness/repo/verif/tests/custom/common/link_verilator.ld"))
RISCV = os.environ.get("RISCV", "/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3")
GCC = f"{RISCV}/bin/riscv-none-elf-gcc"
NM = f"{RISCV}/bin/riscv-none-elf-nm"
FLAGS = ["-march=rv64imafdc_zicsr_zifencei_zba_zbb_zbs_zicond", "-mabi=lp64d",
         "-mcmodel=medany", "-O2", "-nostdlib", "-nostartfiles", "-DITER=4"]
MODELS = {
    "D1": os.environ.get("D1_MODEL", "/opt/testharness/runs/hyp8-dualldoff-wt-lat80/output/model/Variane_testharness"),
    "D4": os.environ.get("D4_MODEL", "/opt/testharness/runs/hyp8-mshr4-wt-lat80/output/model/Variane_testharness"),
    "DL": os.environ.get("DL_MODEL", "/opt/testharness/runs/hyp8-kfix1-wt-lat80/output/model/Variane_testharness"),
}
MAXCYC = int(os.environ.get("MLP_MAXCYC", "4000000"))


def log(*a):
    print(f"[{time.strftime('%H:%M:%S')}]", *a, flush=True)


def tohost(elf: Path) -> str:
    syms = subprocess.check_output([NM, "-n", str(elf)], text=True)
    th = [l for l in syms.splitlines() if l.endswith(" tohost")]
    return "0x" + format(int(th[0].split()[0], 16), "x") if th else "0x80001000"


def parse(t: str) -> dict:
    d = {}
    m = re.search(r"ipc=([\d.]+)", t)
    d["ipc"] = float(m.group(1)) if m else None
    m = re.search(r"final cyc=(\d+)", t)
    d["cyc"] = int(m.group(1)) if m else None
    mm = re.search(r"mem: .*?dmiss=(\d+).*?mshr_occ\{[^}]*\}=\{([^}]*)\} mshr_full=(\d+).*?rtab_full=(\d+).*?mem_viol=(\d+)", t)
    if mm:
        d.update(dmiss=int(mm.group(1)), mshr=mm.group(2), mshr_full=int(mm.group(3)),
                 rtab=int(mm.group(4)), memviol=int(mm.group(5)))
    d["succ"] = bool(re.search(r"\*\*\* SUCCESS \*\*\*", t))
    d["bcap"] = "cycle budget reached" in t
    return d


def run(model: str, elf: Path, tag: str) -> dict:
    cmd = [model, f"+tohost_addr={tohost(elf)}", "+debug_disable", f"+max-cycles={MAXCYC}",
           "+cycle-count", "+stall_census", "+core_notrace", "+rvfi_notrace", str(elf)]
    lf = WORK / f"{tag}.log"
    t0 = time.time()
    with lf.open("w") as fh:
        subprocess.run(cmd, stdout=fh, stderr=subprocess.STDOUT, timeout=3600)
    d = parse(lf.read_text(errors="replace"))
    d["wall"] = round(time.time() - t0, 1)
    return d


def main() -> int:
    elf = ELF
    if not elf.is_file():
        src = Path(os.environ.get("MLP_SRC", "/opt/testharness/repo/verif/tests/custom/multicore/mc_readmlp.S"))
        r = subprocess.run([GCC, *FLAGS, "-T", str(LD), str(src), "-o", str(elf)],
                           capture_output=True, text=True)
        if r.returncode:
            log("COMPILE FAIL", r.stderr[-500:])
            return 1
        log("compiled", elf)
    res = {}
    for mn, mp in MODELS.items():
        if not Path(mp).is_file():
            log("MISSING", mp)
            continue
        d = run(mp, elf, f"readmlp_{mn}")
        res[mn] = d
        log(f"{mn}: ipc={d.get('ipc')} cyc={d.get('cyc')} dmiss={d.get('dmiss')} "
            f"mshr_occ={d.get('mshr')} mshr_full={d.get('mshr_full')} rtab={d.get('rtab')} "
            f"memviol={d.get('memviol')} succ={d.get('succ')} bcap={d.get('bcap')} wall={d['wall']}s")
    if "DL" in res and "D1" in res:
        dl, d1 = res["DL"], res["D1"]
        if dl.get("cyc") and d1.get("cyc"):
            log(f"VERDICT DL-vs-D1: cyc {d1['cyc']} -> {dl['cyc']} "
                f"({100*(d1['cyc']-dl['cyc'])/d1['cyc']:.2f}% fewer), "
                f"mshr_occ {d1.get('mshr')} -> {dl.get('mshr')}")
    log("done")
    return 0


if __name__ == "__main__":
    sys.exit(main())
