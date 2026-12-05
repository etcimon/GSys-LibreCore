#!/usr/bin/env python3
import re
from pathlib import Path

M = Path("/opt/testharness/runs/hyp8-mc-csrfix-aggregate-t1/output/model")

def peek(fn, label, max_l=28):
    fp = M / fn
    if not fp.is_file():
        print(f"=== {label}: MISSING ==="); return
    lines = fp.read_text(errors="replace").splitlines()
    bi = next((i+1 for i, l in enumerate(lines) if "// Body" in l), 0)
    print(f"\n=== {label} ({fn}, {len(lines)} lines) ===")
    for l in lines[bi:bi+max_l]:
        print(" ", l[:155])

peek("Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__503.cpp", "i_bank.e_q / wk_h2 (__503)")
peek("Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__855.cpp", "same_rd_as_rs (__855)")
peek("Vg6lc_testharness_g6lc_core__pi37__DepSet_h53a8106c__114.cpp", "i_g6lc__1223 (__114)")

# Find gen_st2_eq.ref_h
import subprocess
g = subprocess.run(["grep", "-rl", "gen_st2_eq__DOT__ref_h", str(M), "--include=*g6lc_core*DepSet*.cpp"],
                   capture_output=True, text=True)
files = g.stdout.splitlines()
print(f"\ngen_st2_eq.ref_h: {len(files)} TUs, first={files[:2]}")
if files:
    peek(Path(files[0]).name, "gen_st2_eq.ref_h")
