#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Remote-only Hyp8 MC i64 snapshot control/save/restore comparison."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys


def compare(model, elf):
    cut = 5000
    flags = ["+debug_disable", "+core_notrace", "+tohost_addr=0x80001000",
             "+rvfi_cycle_stamp", "+rvfi_trace_lo=5100", "+max-cycles=200000",
             "+time_out=200000"]
    env = dict(PATH=os.environ["PATH"], G6LC_SIM_THREADS="2")
    image = Path("save/snapshot.part").resolve()
    results = {}
    for name, extra in (("control", {}), ("save", {"G6LC_SAVE_CYCLE": str(cut)}),
                        ("resume", {"G6LC_RESTORE": str(image), "G6LC_EXPECT_CYCLE": str(cut)})):
        out = Path(name)
        out.mkdir()
        (out / "console.in").touch()
        log = out / "run.log"
        with log.open("xb") as f:
            proc = subprocess.run([model, *flags, elf], cwd=out, env={**env, **extra},
                                  stdout=f, stderr=subprocess.STDOUT, timeout=600)
        text = log.read_text(errors="replace")
        if name == "save":
            if proc.returncode != 75 or f"[snapshot] saved cycle={cut}" not in text:
                raise RuntimeError("save failed")
            continue
        if name == "resume" and f"[snapshot] restored cycle={cut}" not in text:
            raise RuntimeError("missing restore acknowledgement")
        match = re.search(r"\*\*\* SUCCESS \*\*\* \(tohost = 0\) after (\d+) cycles\s*$", text, re.M)
        if proc.returncode or not match or not cut < int(match[1]) < 200000:
            raise RuntimeError(f"{name}: missing bounded tohost success")
        traces = {p.name: hashlib.sha256(p.read_bytes()).hexdigest()
                  for p in out.glob("trace_rvfi_hart_*.dasm") if p.stat().st_size}
        if set(traces) != {f"trace_rvfi_hart_{i:02}.dasm" for i in (0, 2, 4, 6)}:
            raise RuntimeError(f"{name}: incomplete MC traces")
        results[name] = dict(cycles=int(match[1]), traces=traces)
    print(json.dumps(results, indent=2))
    if results["control"] != results["resume"]:
        raise RuntimeError("post-cut RVFI or exit cycle mismatch")
    print("PASS: post-cut RVFI and exit cycle match")


if __name__ == "__main__":
    if os.environ.get("TH_OUT_DIR"):
        os.chdir(os.environ["TH_OUT_DIR"])
        compare(Path(os.environ["HYP8_MODEL"]).resolve(), Path(os.environ["HYP8_ELF"]).resolve())
    elif sys.platform == "linux" and os.environ.get("TH_RUN_DIR"):
        compare(*(Path(arg).resolve() for arg in sys.argv[1:]))
    else:
        raise SystemExit("run via testharness_proxy.py py with HYP8_MODEL and HYP8_ELF")
