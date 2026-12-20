#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Generic hyp8 model smoke runner. Usage: smoke_generic.py <run_tag> [outdir]
Runs the spec-clean correctness probes + regression smokes on a built model.
"""
import json
import re
import subprocess
import sys
import time
from pathlib import Path

TESTS = [
    ("hyp8_spec_walk_clean", 400000),
    ("hyp8_spec_bus_clean",  400000),
    ("hyp8_ghost_commit",    400000),
    ("hyp8_branch_cancel",   400000),
    ("hyp8_sv39_load",       400000),
    ("hyp8_ctx_switch_clean", 400000),
    ("hyp8_trap_entry_clean", 400000),
    ("hyp8_csr_flush_skip",  400000),
    ("hyp8_amo_store_order", 400000),
    ("hyp8_amo_ready_order", 400000),
    ("hyp8_lrsc_store",      400000),
    ("hyp8_amocas",          400000),
    ("hyp8_zkn_kat",         400000),
]
CLASSES = {
    "axi_r_err": r"R Response Errored",
    "axi_b_err": r"B Response Errored",
    "ptw_err":   r"^\[ptw-err\]",
    "walkerr":   r"walkErr",
    "hang":      r"^\[hang\]",
    "model_err": r"%Error",
}


def log(*a):
    print(f"[{time.strftime('%H:%M:%S')}]", *a, flush=True)


def parse(txt: str) -> dict:
    d = {}
    m = re.search(r"\*\*\* SUCCESS \*\*\*.*after (\d+) cycles", txt)
    if m:
        d["cyc"] = int(m.group(1))
    f = re.search(r"\*\*\* FAILED \*\*\*.*tohost = (\S+)", txt)
    if f:
        d["tohost"] = f.group(1)
    d["succ"] = bool(m)
    census = {k: len(re.findall(v, txt, re.M)) for k, v in CLASSES.items()}
    d["census"] = {k: v for k, v in census.items() if v}
    mm = re.search(r"mem: .*?dmiss=(\d+).*?mshr_occ\{([^}]*)\}", txt)
    if mm:
        d["dmiss"] = int(mm.group(1))
        d["mshr"] = mm.group(2)
    return d


def main() -> int:
    tag = sys.argv[1]
    out = Path(sys.argv[2]) if len(sys.argv) > 2 else Path(f"/tmp/smoke_{tag}")
    run_dir = Path(f"/opt/testharness/runs/{tag}/output")
    model = run_dir / "model" / "Variane_testharness"
    inputs = run_dir / "inputs"
    out.mkdir(parents=True, exist_ok=True)
    assert model.is_file(), f"model missing: {model}"
    results = {}
    for name, maxcyc in TESTS:
        elf = inputs / f"{name}.elf"
        if not elf.is_file():
            log(f"{name}: MISSING elf")
            results[name] = {"state": "missing"}
            continue
        logf = out / f"{name}.log"
        cmd = [str(model), "+tohost_addr=0x80001000", "+debug_disable",
               f"+max-cycles={maxcyc}", "+cycle-count", "+stall_census",
               "+core_notrace", "+rvfi_notrace", str(elf)]
        t0 = time.time()
        try:
            with logf.open("w") as fh:
                subprocess.run(cmd, stdout=fh, stderr=subprocess.STDOUT, timeout=1800)
        except subprocess.TimeoutExpired:
            log(f"{name}: TIMEOUT")
            results[name] = {"state": "timeout"}
            continue
        d = parse(logf.read_text(errors="replace"))
        d["wall"] = round(time.time() - t0, 1)
        state = "PASS" if d["succ"] and not d["census"] else ("FAIL" if not d["succ"] else "DIRTY")
        d["state"] = state
        results[name] = d
        log(f"{name:24s} {state:5s} cyc={d.get('cyc')} tohost={d.get('tohost')} "
            f"dmiss={d.get('dmiss')} census={d['census']} wall={d['wall']}s")
    (out / "smoke-results.json").write_text(json.dumps(results, indent=2))
    npass = sum(1 for d in results.values() if d.get("state") == "PASS")
    log(f"DONE {npass}/{len(TESTS)} clean-pass -> {out/'smoke-results.json'}")
    return 0 if npass == len(TESTS) else 1


if __name__ == "__main__":
    sys.exit(main())
